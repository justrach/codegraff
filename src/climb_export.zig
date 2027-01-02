//! Headless reproducer replay, secret/path redaction, failure fingerprinting,
//! and redacted GitHub issue / draft-PR preview with explicit publish gate (#2075).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const sandbox = @import("climb_sandbox.zig");
const types = @import("climb_types.zig");
const verify = @import("climb_verify.zig");

pub const ReplayResult = struct {
    run_id: []const u8,
    base_sha: []const u8,
    reproduced_on_base: bool,
    base_failing: u32,
    base_passing: u32,
    base_skipped: u32,
    winner_checked: bool = false,
    winner_passed: bool = false,
    observed_failure: []const u8 = "",
    reproducer_path: ?[]const u8 = null,
};

pub const ExportPreview = struct {
    run_id: []const u8,
    mode: []const u8, // "issue" | "draft-pr"
    title: []const u8,
    body_markdown: []const u8,
    fingerprint: []const u8,
    duplicate_of: ?[]const u8 = null,
    remote_written: bool = false,
    replay_command: []const u8,
};

const FingerprintEntry = struct {
    fingerprint: []const u8,
    run_id: []const u8,
};

fn isSecretChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

/// Redact API tokens, bearer headers, env assignments, and local user paths.
pub fn redactText(arena: Allocator, input: []const u8) ![]const u8 {
    var cur = try arena.dupe(u8, input);
    const prefixes = [_][]const u8{ "cg_sk_", "sk-", "ghp_", "github_pat_", "xai-", "glpat-" };
    for (prefixes) |pref| {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < cur.len) {
            if (std.mem.startsWith(u8, cur[i..], pref)) {
                try out.appendSlice(arena, "[REDACTED]");
                i += pref.len;
                while (i < cur.len and isSecretChar(cur[i])) : (i += 1) {}
            } else {
                try out.append(arena, cur[i]);
                i += 1;
            }
        }
        cur = out.items;
    }
    const home_prefixes = [_][]const u8{ "/Users/", "/home/" };
    for (home_prefixes) |hp| {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < cur.len) {
            if (std.mem.startsWith(u8, cur[i..], hp)) {
                try out.appendSlice(arena, "<home>/");
                i += hp.len;
                while (i < cur.len and cur[i] != '/' and cur[i] != ' ' and cur[i] != '\n' and cur[i] != '\r' and cur[i] != '"' and cur[i] != '\'') : (i += 1) {}
                if (i < cur.len and cur[i] == '/') i += 1;
            } else {
                try out.append(arena, cur[i]);
                i += 1;
            }
        }
        cur = out.items;
    }
    return redactEnvAssignments(arena, cur);
}

fn redactEnvAssignments(arena: Allocator, input: []const u8) ![]const u8 {
    const keys = [_][]const u8{ "GH_TOKEN=", "GITHUB_TOKEN=", "API_KEY=", "SECRET=", "ACCESS_TOKEN=" };
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        var matched = false;
        for (keys) |k| {
            if (std.mem.startsWith(u8, input[i..], k)) {
                try out.appendSlice(arena, k);
                try out.appendSlice(arena, "[REDACTED]");
                i += k.len;
                while (i < input.len and input[i] != ' ' and input[i] != '\n' and input[i] != '\r' and input[i] != '\t' and input[i] != '"' and input[i] != '\'') : (i += 1) {}
                matched = true;
                break;
            }
        }
        if (!matched) {
            try out.append(arena, input[i]);
            i += 1;
        }
    }
    return out.items;
}

pub fn failureFingerprint(arena: Allocator, check_cmd: []const u8, raw_failure: []const u8) ![]const u8 {
    const redacted = try redactText(arena, raw_failure);
    const trimmed = std.mem.trim(u8, redacted, " \t\r\n");
    const first_block = trimmed[0..@min(trimmed.len, 240)];
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(check_cmd);
    hasher.update("\n");
    hasher.update(first_block);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return arena.dupe(u8, hex[0..16]);
}

fn readFingerprints(io: Io, arena: Allocator, repo_root: []const u8) []const FingerprintEntry {
    const p = types.fingerprintsPath(arena, repo_root) catch return &.{};
    const text = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 20)) catch return &.{};
    return std.json.parseFromSliceLeaky([]const FingerprintEntry, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch &.{};
}

fn findDuplicate(entries: []const FingerprintEntry, fp: []const u8, run_id: []const u8) ?[]const u8 {
    for (entries) |e| {
        if (std.mem.eql(u8, e.fingerprint, fp) and !std.mem.eql(u8, e.run_id, run_id)) return e.run_id;
    }
    return null;
}

fn recordFingerprint(io: Io, arena: Allocator, repo_root: []const u8, fp: []const u8, run_id: []const u8) !void {
    const existing = readFingerprints(io, arena, repo_root);
    for (existing) |e| if (std.mem.eql(u8, e.fingerprint, fp) and std.mem.eql(u8, e.run_id, run_id)) return;
    var list: std.ArrayList(FingerprintEntry) = .empty;
    try list.appendSlice(arena, existing);
    try list.append(arena, .{ .fingerprint = fp, .run_id = run_id });
    try types.writeJsonFile(io, arena, try types.fingerprintsPath(arena, repo_root), list.items);
}

/// Replay a saved hill-climb run headlessly from a fresh detached checkout of
/// `base_sha`. Uses zero model calls, credentials, or chat history.
pub fn replay(gpa: Allocator, io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, base_env: *const std.process.Environ.Map) !ReplayResult {
    const manifest = try types.readManifest(io, arena, repo_root, run_id);
    const task = manifest.task;
    const wt_path = try std.fmt.allocPrint(arena, "{s}/.graff/worktrees/climb-{s}-replay", .{ repo_root, run_id });
    const tmp_dir = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/replay-tmp", .{ repo_root, types.runs_root, run_id });
    defer sandbox.removeWorktree(gpa, io, repo_root, wt_path);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    try Io.Dir.cwd().createDirPath(io, tmp_dir);
    if (std.fs.path.dirname(wt_path)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    const add_out = try sandbox.runGit(gpa, io, repo_root, &.{ "worktree", "add", "--detach", wt_path, task.base_sha });
    gpa.free(add_out);

    if (manifest.smallest_reproducer_path) |rel| {
        if (task.reproducer_file) |rf| {
            const src = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/{s}", .{ repo_root, types.runs_root, run_id, rel });
            if (Io.Dir.cwd().readFileAlloc(io, src, arena, .limited(256 * 1024))) |bytes| {
                const dst = try std.fmt.allocPrint(arena, "{s}/{s}", .{ wt_path, rf });
                if (std.fs.path.dirname(dst)) |d| try Io.Dir.cwd().createDirPath(io, d);
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = bytes });
            } else |_| {}
        }
    }

    const env_info: sandbox.AgentEnv = .{ .agent_id = "replay", .wt_path = wt_path, .branch = "", .private_root = tmp_dir, .tmp_dir = tmp_dir, .cache_dir = tmp_dir, .home_dir = tmp_dir, .state_dir = tmp_dir, .port_base = 29_500, .isolation = .{ .mode = "worktree_only", .note = "" } };
    var env_map = try sandbox.buildScrubbedEnv(gpa, arena, base_env, env_info, if (task.seeds.len > 0) task.seeds[0] else null);
    defer env_map.deinit();

    if (task.setup_cmd) |s| _ = try sandbox.runShellTracked(gpa, io, arena, wt_path, s, &env_map, tmp_dir, task.check_timeout_ms, null, null, null);
    const base = try verify.runChecks(gpa, io, arena, wt_path, task.checks, &env_map, tmp_dir, task.check_timeout_ms);
    var res: ReplayResult = .{
        .run_id = run_id,
        .base_sha = task.base_sha,
        .reproduced_on_base = base.failing > 0,
        .base_failing = base.failing,
        .base_passing = base.passing,
        .base_skipped = base.skipped,
        .observed_failure = base.observed_failure,
        .reproducer_path = manifest.smallest_reproducer_path,
    };

    if (manifest.winner_patch_rel_path) |prel| {
        const ppath = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/{s}", .{ repo_root, types.runs_root, run_id, prel });
        if (Io.Dir.cwd().readFileAlloc(io, ppath, arena, .limited(2 << 20))) |patch_bytes| {
            const reset_out = try sandbox.runGit(gpa, io, wt_path, &.{ "reset", "--hard", task.base_sha });
            gpa.free(reset_out);
            const clean_out = try sandbox.runGit(gpa, io, wt_path, &.{ "clean", "-fd" });
            gpa.free(clean_out);
            const apply_p = try std.fmt.allocPrint(arena, "{s}/win.patch", .{tmp_dir});
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = apply_p, .data = patch_bytes });
            const ao = try sandbox.runGit(gpa, io, wt_path, &.{ "apply", "--whitespace=nowarn", apply_p });
            gpa.free(ao);
            const post = try verify.runChecks(gpa, io, arena, wt_path, task.checks, &env_map, tmp_dir, task.check_timeout_ms);
            const held = try verify.runChecks(gpa, io, arena, wt_path, task.held_out_checks, &env_map, tmp_dir, task.check_timeout_ms);
            res.winner_checked = true;
            res.winner_passed = (post.failing == 0 and held.failing == 0 and !post.timed_out and !held.timed_out);
        } else |_| {}
    }
    return res;
}

pub fn buildPreview(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, test_only: bool) !ExportPreview {
    const view = try types.loadRunView(io, arena, repo_root, run_id);
    const m = view.manifest;
    const primary_cmd = if (m.task.checks.len > 0) m.task.checks[0] else "";
    const fp = try failureFingerprint(arena, primary_cmd, m.baseline.observed_failure);
    const dup = findDuplicate(readFingerprints(io, arena, repo_root), fp, run_id);
    const has_fix = !test_only and m.winner_agent_id != null;
    const mode = if (has_fix) "draft-pr" else "issue";
    const replay_cmd = try std.fmt.allocPrint(arena, "graff climb replay {s}", .{run_id});
    const redacted_obs = try redactText(arena, m.baseline.observed_failure);
    const fixture_text = if (m.smallest_reproducer_path) |rel| blk: {
        const full = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/{s}", .{ repo_root, types.runs_root, run_id, rel });
        const raw = Io.Dir.cwd().readFileAlloc(io, full, arena, .limited(16 * 1024)) catch "";
        break :blk try redactText(arena, raw);
    } else "";

    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("## Reproducer summary\n\n- Task: {s}\n- Base SHA: `{s}`\n- Fingerprint: `{s}`\n", .{ m.task.title, m.task.base_sha, fp });
    if (dup) |d| try w.print("- Duplicate of run: `{s}`\n", .{d});
    try w.print("- Replay: `{s}`\n", .{replay_cmd});
    if (m.task.seeds.len > 0) try w.print("- Seed: `{s}`\n", .{m.task.seeds[0]});
    try w.print("- Isolation: `{s}` ({s})\n- Stop reason: `{s}`\n", .{ m.isolation_mode, m.isolation_note, m.stop_reason });
    if (has_fix) try w.print("\nCommit 1: minimized failing test fixture.\nCommit 2: candidate fix from `{s}`.\n", .{m.winner_agent_id.?});
    try w.print("\n## Expected vs observed\n\n- Expected: checks pass (0 failing)\n- Observed on base: {d} passing, {d} failing, {d} skipped ({d}/{d} repeats failed)\n\n```\n{s}\n```\n", .{
        m.baseline.passing,
        m.baseline.failing,
        m.baseline.skipped,
        m.baseline.intermittent_failures,
        m.baseline.repeats,
        redacted_obs,
    });
    if (fixture_text.len > 0) try w.print("\n## Minimized fixture\n\n```\n{s}\n```\n", .{fixture_text});

    return .{
        .run_id = run_id,
        .mode = mode,
        .title = try std.fmt.allocPrint(arena, "Reproducer: {s} [{s}]", .{ m.task.title, fp }),
        .body_markdown = aw.writer.buffered(),
        .fingerprint = fp,
        .duplicate_of = dup,
        .remote_written = false,
        .replay_command = replay_cmd,
    };
}

/// Export preview by default; remote GitHub writes require BOTH `publish=true`
/// and `approve_remote=true`.
pub fn exportRun(gpa: Allocator, io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, test_only: bool, publish: bool, approve_remote: bool) !ExportPreview {
    var preview = try buildPreview(io, arena, repo_root, run_id, test_only);
    if (!(publish and approve_remote)) {
        try recordFingerprint(io, arena, repo_root, preview.fingerprint, run_id);
        return preview;
    }
    const body_path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/export-body.md", .{ repo_root, types.runs_root, run_id });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = body_path, .data = preview.body_markdown });
    const argv: []const []const u8 = if (std.mem.eql(u8, preview.mode, "draft-pr"))
        &.{ "gh", "pr", "create", "--draft", "--title", preview.title, "--body-file", body_path }
    else
        &.{ "gh", "issue", "create", "--title", preview.title, "--body-file", body_path };
    const r = try @import("process_runner.zig").runCapped(gpa, io, argv, 64 * 1024, 64 * 1024, 30_000);
    defer {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
    if (!@import("process_runner.zig").ranOk(r)) return error.GitHubExportFailed;
    preview.remote_written = true;
    try recordFingerprint(io, arena, repo_root, preview.fingerprint, run_id);
    return preview;
}
