//! Canonical schemas and durable storage for isolated multi-agent hill-climb
//! runs (#2075). Shared verbatim across `graff climb`, ACP `graff/climb`, and
//! the TypeScript SDK (`sdk/ts/climb.ts`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const credential_store = @import("credential_store.zig");

pub const schema_version = "codegraff.climb.v1";
pub const runs_root = ".graff/climb";

pub const MetricDirection = enum {
    minimize,
    maximize,
};

pub const RunStatus = enum {
    running,
    paused,
    completed,
    failed,
};

pub const AttemptOutcome = enum {
    accepted,
    rejected_allowed_paths,
    rejected_scorer_tamper,
    rejected_deleted_assertion,
    rejected_regression,
    rejected_held_out,
    rejected_timeout,
    rejected_worse_metric,
    failed_checks,
    skipped,
    cancelled,
};

pub const TaskSpec = struct {
    id: []const u8,
    title: []const u8,
    base_sha: []const u8,
    setup_cmd: ?[]const u8 = null,
    allowed_paths: []const []const u8 = &.{},
    checks: []const []const u8,
    held_out_checks: []const []const u8 = &.{},
    scorer_paths: []const []const u8 = &.{},
    metric_cmd: ?[]const u8 = null,
    metric_direction: MetricDirection = .minimize,
    seeds: []const []const u8 = &.{},
    baseline_repeats: u32 = 1,
    check_timeout_ms: u32 = 30_000,
    plateau_limit: u32 = 3,
    reproducer_file: ?[]const u8 = null,
};

pub const SharedBudget = struct {
    max_attempts: u32 = 10,
    max_calls: u32 = 100,
    max_tokens: u64 = 1_000_000,
    max_wall_ms: u64 = 600_000,
    spent_attempts: u32 = 0,
    spent_calls: u32 = 0,
    spent_tokens: u64 = 0,
    spent_wall_ms: u64 = 0,

    pub fn exhausted(b: SharedBudget) bool {
        if (b.spent_attempts >= b.max_attempts) return true;
        if (b.spent_calls >= b.max_calls) return true;
        if (b.spent_tokens >= b.max_tokens) return true;
        if (b.spent_wall_ms >= b.max_wall_ms) return true;
        return false;
    }
};

pub const AgentSpec = struct {
    id: []const u8,
    hypothesis: []const u8,
    allowed_paths: []const []const u8 = &.{},
    attempt_cmds: []const []const u8,
};

pub const RunSpec = struct {
    run_id: ?[]const u8 = null,
    task: TaskSpec,
    budget: SharedBudget = .{},
    agents: []const AgentSpec,
};

pub const BaselineResult = struct {
    passing: u32 = 0,
    failing: u32 = 0,
    skipped: u32 = 0,
    repeats: u32 = 0,
    intermittent_failures: u32 = 0,
    metric: ?f64 = null,
    variance: ?f64 = null,
    observed_failure: []const u8 = "",
    reproduced_on_base: bool = false,
};

pub const AttemptRecord = struct {
    agent_id: []const u8,
    attempt_index: u32,
    hypothesis: []const u8,
    branch: []const u8,
    worktree_path: []const u8,
    isolation_mode: []const u8,
    latest_diff: []const u8 = "",
    passing_checks: u32 = 0,
    failing_checks: u32 = 0,
    skipped_checks: u32 = 0,
    held_out_passed: bool = false,
    baseline_metric: ?f64 = null,
    current_metric: ?f64 = null,
    metric_variance: ?f64 = null,
    duration_ms: u64 = 0,
    calls_used: u32 = 0,
    tokens_used: u64 = 0,
    outcome: AttemptOutcome,
    stop_reason: []const u8 = "",
    reproducer_rel_path: ?[]const u8 = null,
    verified_sha: []const u8 = "",
    detail: []const u8 = "",
};

pub const AgentSummary = struct {
    agent_id: []const u8,
    hypothesis: []const u8,
    branch: []const u8,
    worktree_path: []const u8,
    isolation_mode: []const u8,
    attempts_run: u32 = 0,
    accepted_attempts: u32 = 0,
    rejected_attempts: u32 = 0,
    passing_checks: u32 = 0,
    failing_checks: u32 = 0,
    skipped_checks: u32 = 0,
    baseline_metric: ?f64 = null,
    current_metric: ?f64 = null,
    metric_variance: ?f64 = null,
    duration_ms: u64 = 0,
    calls_used: u32 = 0,
    tokens_used: u64 = 0,
    latest_diff: []const u8 = "",
    verified_sha: []const u8 = "",
    patch_rel_path: ?[]const u8 = null,
    stop_reason: []const u8 = "",
    finished: bool = false,
};

pub const RunManifest = struct {
    schema: []const u8 = schema_version,
    run_id: []const u8,
    repo_root: []const u8 = "",
    task: TaskSpec,
    agents: []const AgentSpec = &.{},
    budget: SharedBudget,
    baseline: BaselineResult = .{},
    isolation_mode: []const u8 = "worktree_only",
    isolation_note: []const u8 = "",
    status: RunStatus = .running,
    stop_reason: []const u8 = "",
    winner_agent_id: ?[]const u8 = null,
    winner_patch_rel_path: ?[]const u8 = null,
    smallest_reproducer_path: ?[]const u8 = null,
    failure_fingerprint: []const u8 = "",
    summaries: []const AgentSummary = &.{},
};

pub const RunView = struct {
    manifest: RunManifest,
    history: []const AttemptRecord,
};

pub fn safeId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    }
    return !std.mem.eql(u8, id, ".") and !std.mem.eql(u8, id, "..");
}

pub fn runDir(arena: Allocator, repo_root: []const u8, run_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ repo_root, runs_root, run_id });
}

pub fn manifestPath(arena: Allocator, repo_root: []const u8, run_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}/manifest.json", .{ repo_root, runs_root, run_id });
}

pub fn historyPath(arena: Allocator, repo_root: []const u8, run_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}/history.jsonl", .{ repo_root, runs_root, run_id });
}

pub fn summaryPath(arena: Allocator, repo_root: []const u8, run_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}/summary.json", .{ repo_root, runs_root, run_id });
}

pub fn reproducersDir(arena: Allocator, repo_root: []const u8, run_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}/reproducers", .{ repo_root, runs_root, run_id });
}

pub fn patchesDir(arena: Allocator, repo_root: []const u8, run_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}/patches", .{ repo_root, runs_root, run_id });
}

pub fn fingerprintsPath(arena: Allocator, repo_root: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/exported-fingerprints.json", .{ repo_root, runs_root });
}

pub fn ensureRunDirs(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const base = try runDir(arena, repo_root, run_id);
    try cwd.createDirPath(io, base);
    try cwd.createDirPath(io, try reproducersDir(arena, repo_root, run_id));
    try cwd.createDirPath(io, try patchesDir(arena, repo_root, run_id));
}

pub fn writeJsonFile(io: Io, arena: Allocator, path: []const u8, value: anytype) !void {
    var aw: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    if (std.fs.path.dirname(path)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch {};
    try credential_store.replaceFile(io, Io.Dir.cwd(), path, aw.writer.buffered(), .default_file);
}

pub fn writeManifest(io: Io, arena: Allocator, repo_root: []const u8, manifest: RunManifest) !void {
    try ensureRunDirs(io, arena, repo_root, manifest.run_id);
    try writeJsonFile(io, arena, try manifestPath(arena, repo_root, manifest.run_id), manifest);
    try writeJsonFile(io, arena, try summaryPath(arena, repo_root, manifest.run_id), manifest.summaries);
}

pub fn readManifest(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8) !RunManifest {
    if (!safeId(run_id)) return error.InvalidRunId;
    const text = try Io.Dir.cwd().readFileAlloc(io, try manifestPath(arena, repo_root, run_id), arena, .limited(4 << 20));
    return std.json.parseFromSliceLeaky(RunManifest, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub fn appendHistory(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, rec: AttemptRecord) !void {
    try ensureRunDirs(io, arena, repo_root, run_id);
    const p = try historyPath(arena, repo_root, run_id);
    const existing = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(16 << 20)) catch "";
    var aw: Io.Writer.Allocating = .init(arena);
    try aw.writer.writeAll(existing);
    try std.json.Stringify.value(rec, .{}, &aw.writer);
    try aw.writer.writeByte('\n');
    try credential_store.replaceFile(io, Io.Dir.cwd(), p, aw.writer.buffered(), .default_file);
}

pub fn readHistory(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8) []const AttemptRecord {
    if (!safeId(run_id)) return &.{};
    const p = historyPath(arena, repo_root, run_id) catch return &.{};
    const text = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(16 << 20)) catch return &.{};
    var out: std.ArrayList(AttemptRecord) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const parsed = std.json.parseFromSliceLeaky(AttemptRecord, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        out.append(arena, parsed) catch break;
    }
    return out.items;
}

pub fn loadRunView(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8) !RunView {
    return .{
        .manifest = try readManifest(io, arena, repo_root, run_id),
        .history = readHistory(io, arena, repo_root, run_id),
    };
}

pub fn loadRunSpec(io: Io, arena: Allocator, path: []const u8) !RunSpec {
    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20));
    return std.json.parseFromSliceLeaky(RunSpec, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub fn newRunId(io: Io, arena: Allocator) ![]const u8 {
    var bytes: [4]u8 = undefined;
    io.random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    const ms: u64 = @intCast(@max(0, @import("util.zig").unixMs(io)));
    return std.fmt.allocPrint(arena, "{x}-{s}", .{ ms, &hex });
}

pub fn parseMetric(output: []const u8) ?f64 {
    var it = std.mem.splitScalar(u8, output, '\n');
    var last: ?f64 = null;
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "METRIC=")) {
            if (std.fmt.parseFloat(f64, std.mem.trim(u8, line["METRIC=".len..], " \t"))) |v| last = v else |_| {}
        } else if (std.fmt.parseFloat(f64, line)) |v| {
            last = v;
        } else |_| {}
    }
    return last;
}
