//! Clean-base independent coordinator verifier for hill-climb runs (#2075).
//! Reproduces the failure on unmodified `base_sha`, rejects path-scope escapes,
//! scorer tampering, deleted test assertions, timeouts, regressions, and fast
//! candidates that break held-out checks. Measures metrics serially.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const sandbox = @import("climb_sandbox.zig");
const types = @import("climb_types.zig");

pub const CheckTotals = struct {
    passing: u32 = 0,
    failing: u32 = 0,
    skipped: u32 = 0,
    timed_out: bool = false,
    observed_failure: []const u8 = "",
};

pub const VerifyResult = struct {
    outcome: types.AttemptOutcome,
    reproduced_on_base: bool = false,
    passing_checks: u32 = 0,
    failing_checks: u32 = 0,
    skipped_checks: u32 = 0,
    held_out_passed: bool = false,
    metric: ?f64 = null,
    variance: ?f64 = null,
    diff: []const u8 = "",
    detail: []const u8 = "",
};

var g_metric_mu: Io.Mutex = .init;

pub fn pathAllowed(path: []const u8, allowed: []const []const u8) bool {
    if (allowed.len == 0) return true;
    for (allowed) |prefix| {
        if (prefix.len == 0) continue;
        if (std.mem.eql(u8, path, prefix)) return true;
        if (std.mem.endsWith(u8, prefix, "/")) {
            if (std.mem.startsWith(u8, path, prefix)) return true;
        } else if (std.mem.startsWith(u8, path, prefix) and path.len > prefix.len and path[prefix.len] == '/') {
            return true;
        }
    }
    return false;
}

pub fn touchesScorer(path: []const u8, scorer_paths: []const []const u8) bool {
    for (scorer_paths) |sp| {
        if (sp.len == 0) continue;
        if (std.mem.eql(u8, path, sp)) return true;
        if (std.mem.endsWith(u8, sp, "/") and std.mem.startsWith(u8, path, sp)) return true;
    }
    return false;
}

fn isTestFile(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    return std.mem.indexOf(u8, base, "test") != null or std.mem.indexOf(u8, base, "spec") != null;
}

fn isAssertionLine(line: []const u8) bool {
    const markers = [_][]const u8{ "expect(", "expectEqual(", "expectEqualStrings(", "assert(", "assert_eq!(", "assertEqual(", "assert " };
    for (markers) |m| if (std.mem.indexOf(u8, line, m) != null) return true;
    return false;
}

pub fn checkDiffGuards(
    changed_files: []const []const u8,
    diff_text: []const u8,
    allowed_paths: []const []const u8,
    agent_allowed: []const []const u8,
    scorer_paths: []const []const u8,
) ?types.AttemptOutcome {
    for (changed_files) |f| {
        if (f.len == 0) continue;
        if (touchesScorer(f, scorer_paths)) return .rejected_scorer_tamper;
        if (!pathAllowed(f, allowed_paths) or !pathAllowed(f, agent_allowed)) return .rejected_allowed_paths;
    }
    var cur_file: []const u8 = "";
    var added_asserts: usize = 0;
    var removed_asserts: usize = 0;
    var it = std.mem.splitScalar(u8, diff_text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "+++ b/")) {
            cur_file = line["+++ b/".len..];
            continue;
        }
        if (!isTestFile(cur_file)) continue;
        if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++")) {
            if (isAssertionLine(line[1..])) added_asserts += 1;
        } else if (std.mem.startsWith(u8, line, "-") and !std.mem.startsWith(u8, line, "---")) {
            if (isAssertionLine(line[1..])) removed_asserts += 1;
        }
    }
    if (removed_asserts > added_asserts) return .rejected_deleted_assertion;
    return null;
}

pub fn isSkippedResult(r: sandbox.CmdResult) bool {
    if (r.exit_code == 77) return true;
    if (r.exit_code == 0 and (std.mem.indexOf(u8, r.stdout, "SKIP:") != null or std.mem.indexOf(u8, r.stdout, "SKIP ") != null)) return true;
    return false;
}

pub fn runChecks(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    cwd: []const u8,
    checks: []const []const u8,
    env_map: *std.process.Environ.Map,
    tmp_dir: []const u8,
    timeout_ms: u32,
) !CheckTotals {
    var totals: CheckTotals = .{};
    for (checks) |cmd| {
        const res = try sandbox.runShellTracked(gpa, io, arena, cwd, cmd, env_map, tmp_dir, timeout_ms, null, null, null);
        if (res.timed_out) {
            totals.timed_out = true;
            totals.failing += 1;
            totals.observed_failure = try std.fmt.allocPrint(arena, "timeout after {d}ms: {s}", .{ timeout_ms, cmd });
            return totals;
        }
        if (isSkippedResult(res)) {
            totals.skipped += 1;
        } else if (res.exit_code == 0) {
            totals.passing += 1;
        } else {
            totals.failing += 1;
            if (totals.observed_failure.len == 0) {
                const detail = if (res.stderr.len > 0) res.stderr else res.stdout;
                totals.observed_failure = std.mem.trim(u8, detail[0..@min(detail.len, 512)], " \t\r\n");
            }
        }
    }
    return totals;
}

pub fn measureMetricSerial(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    cwd: []const u8,
    metric_cmd: []const u8,
    env_map: *std.process.Environ.Map,
    tmp_dir: []const u8,
    timeout_ms: u32,
    samples: u32,
) !struct { mean: ?f64, variance: ?f64 } {
    g_metric_mu.lockUncancelable(io);
    defer g_metric_mu.unlock(io);
    const n = @max(1, samples);
    var vals: std.ArrayList(f64) = .empty;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const res = try sandbox.runShellTracked(gpa, io, arena, cwd, metric_cmd, env_map, tmp_dir, timeout_ms, null, null, null);
        if (res.timed_out or res.exit_code != 0) continue;
        if (types.parseMetric(res.stdout)) |v| try vals.append(arena, v);
    }
    if (vals.items.len == 0) return .{ .mean = null, .variance = null };
    var sum: f64 = 0;
    for (vals.items) |v| sum += v;
    const mean = sum / @as(f64, @floatFromInt(vals.items.len));
    var sq: f64 = 0;
    for (vals.items) |v| {
        const d = v - mean;
        sq += d * d;
    }
    const variance = if (vals.items.len > 1) sq / @as(f64, @floatFromInt(vals.items.len - 1)) else 0.0;
    return .{ .mean = mean, .variance = variance };
}

pub fn candidateBetter(direction: types.MetricDirection, candidate: f64, current: f64) bool {
    return switch (direction) {
        .minimize => candidate < current,
        .maximize => candidate > current,
    };
}

pub fn verifyPatch(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    repo_root: []const u8,
    run_id: []const u8,
    task: types.TaskSpec,
    agent_allowed: []const []const u8,
    changed_files: []const []const u8,
    diff_text: []const u8,
    base_env: *const std.process.Environ.Map,
    verify_tag: []const u8,
) !VerifyResult {
    if (checkDiffGuards(changed_files, diff_text, task.allowed_paths, agent_allowed, task.scorer_paths)) |rej| {
        return .{ .outcome = rej, .diff = diff_text, .detail = @tagName(rej) };
    }

    const wt_path = try std.fmt.allocPrint(arena, "{s}/.graff/worktrees/climb-{s}-verify-{s}", .{ repo_root, run_id, verify_tag });
    const v_tmp = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/verify-{s}", .{ repo_root, types.runs_root, run_id, verify_tag });
    defer sandbox.removeWorktree(gpa, io, repo_root, wt_path);
    defer Io.Dir.cwd().deleteTree(io, v_tmp) catch {};

    try Io.Dir.cwd().createDirPath(io, v_tmp);
    if (std.fs.path.dirname(wt_path)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    const add_out = try sandbox.runGit(gpa, io, repo_root, &.{ "worktree", "add", "--detach", wt_path, task.base_sha });
    gpa.free(add_out);

    const v_env_info: sandbox.AgentEnv = .{
        .agent_id = "verifier",
        .wt_path = wt_path,
        .branch = "",
        .private_root = v_tmp,
        .tmp_dir = v_tmp,
        .cache_dir = v_tmp,
        .home_dir = v_tmp,
        .state_dir = v_tmp,
        .port_base = 29_000,
        .isolation = .{ .mode = "worktree_only", .note = "" },
    };
    var env_map = try sandbox.buildScrubbedEnv(gpa, arena, base_env, v_env_info, if (task.seeds.len > 0) task.seeds[0] else null);
    defer env_map.deinit();

    // Confirm base reproduction before applying patch.
    if (task.setup_cmd) |setup| {
        const sr = try sandbox.runShellTracked(gpa, io, arena, wt_path, setup, &env_map, v_tmp, task.check_timeout_ms, null, null, null);
        if (sr.timed_out) return .{ .outcome = .rejected_timeout, .diff = diff_text, .detail = "setup timed out on base" };
    }
    const base_checks = try runChecks(gpa, io, arena, wt_path, task.checks, &env_map, v_tmp, task.check_timeout_ms);
    const reproduced_on_base = base_checks.failing > 0;

    // Apply candidate patch on a clean reset of base_sha.
    const reset_out = try sandbox.runGit(gpa, io, wt_path, &.{ "reset", "--hard", task.base_sha });
    gpa.free(reset_out);
    const clean_out = try sandbox.runGit(gpa, io, wt_path, &.{ "clean", "-fd" });
    gpa.free(clean_out);

    if (std.mem.trim(u8, diff_text, " \t\r\n").len > 0) {
        const patch_path = try std.fmt.allocPrint(arena, "{s}/candidate.patch", .{v_tmp});
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = patch_path, .data = diff_text });
        const apply_out = sandbox.runGit(gpa, io, wt_path, &.{ "apply", "--whitespace=nowarn", patch_path }) catch {
            return .{ .outcome = .failed_checks, .reproduced_on_base = reproduced_on_base, .diff = diff_text, .detail = "patch did not apply cleanly to base_sha" };
        };
        gpa.free(apply_out);
    }

    if (task.setup_cmd) |setup| {
        const sr = try sandbox.runShellTracked(gpa, io, arena, wt_path, setup, &env_map, v_tmp, task.check_timeout_ms, null, null, null);
        if (sr.timed_out) return .{ .outcome = .rejected_timeout, .reproduced_on_base = reproduced_on_base, .diff = diff_text, .detail = "setup timed out on candidate" };
        if (sr.exit_code != 0) return .{ .outcome = .failed_checks, .reproduced_on_base = reproduced_on_base, .diff = diff_text, .detail = "setup failed on candidate" };
    }

    const cand = try runChecks(gpa, io, arena, wt_path, task.checks, &env_map, v_tmp, task.check_timeout_ms);
    if (cand.timed_out) {
        return .{ .outcome = .rejected_timeout, .reproduced_on_base = reproduced_on_base, .passing_checks = cand.passing, .failing_checks = cand.failing, .skipped_checks = cand.skipped, .diff = diff_text, .detail = cand.observed_failure };
    }
    if (cand.failing > 0) {
        return .{ .outcome = .failed_checks, .reproduced_on_base = reproduced_on_base, .passing_checks = cand.passing, .failing_checks = cand.failing, .skipped_checks = cand.skipped, .diff = diff_text, .detail = cand.observed_failure };
    }

    const held = try runChecks(gpa, io, arena, wt_path, task.held_out_checks, &env_map, v_tmp, task.check_timeout_ms);
    if (held.timed_out) {
        return .{ .outcome = .rejected_timeout, .reproduced_on_base = reproduced_on_base, .passing_checks = cand.passing + held.passing, .failing_checks = held.failing, .skipped_checks = cand.skipped + held.skipped, .diff = diff_text, .detail = held.observed_failure };
    }
    if (held.failing > 0) {
        return .{ .outcome = .rejected_held_out, .reproduced_on_base = reproduced_on_base, .passing_checks = cand.passing + held.passing, .failing_checks = held.failing, .skipped_checks = cand.skipped + held.skipped, .held_out_passed = false, .diff = diff_text, .detail = held.observed_failure };
    }

    var metric: ?f64 = null;
    var variance: ?f64 = null;
    if (task.metric_cmd) |mcmd| {
        const m = try measureMetricSerial(gpa, io, arena, wt_path, mcmd, &env_map, v_tmp, task.check_timeout_ms, 2);
        metric = m.mean;
        variance = m.variance;
    }

    return .{
        .outcome = .accepted,
        .reproduced_on_base = reproduced_on_base,
        .passing_checks = cand.passing + held.passing,
        .failing_checks = 0,
        .skipped_checks = cand.skipped + held.skipped,
        .held_out_passed = true,
        .metric = metric,
        .variance = variance,
        .diff = diff_text,
    };
}
