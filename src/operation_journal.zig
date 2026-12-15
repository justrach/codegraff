//! Opt-in, single-writer execution log. The data model is an allowlist: no
//! free text, paths, arguments, tool output, or upstream identifiers on disk.
//! Unlike a trace, failure to record intent must prevent new dispatch.
const std = @import("std");
const Io = std.Io;
const tools = @import("tools.zig");
const eq = std.mem.eql;

pub const Phase = enum { prepared, started, observed, delivered, turn_begin, turn_end, turn_error, model_request, model_error, receipt, schedule, paused, resumed, cancelled };
pub const Kind = enum { read, write, edit, shell, delegate, join, verify, completion, other };
pub const Outcome = enum { none, ok, failed, cancelled, pending, conflict };
pub const Record = struct {
    v: u8 = 1,
    seq: u32 = 0,
    phase: Phase,
    op: u32 = 0,
    worker: u32 = 0,
    kind: Kind = .other,
    outcome: Outcome = .none,
    t_ms: i64 = 0,
    // Per-invocation, keyed, for grouping equivalent inputs, not reproduction.
    input: ?u32 = null,
    // Only for write_file. Private: never put content digests in an export.
    expected: ?[32]u8 = null,
    receipt: ?Receipt = null,
    schedule: ?Schedule = null,
};
pub const Schedule = struct {
    index: u32,
    wave: u32,
    width: u32,
    background: bool,
    shared_writer: bool,
    path_count: u32,
    prerequisites: u32,
    reason: enum { independent, overlap, dependency, capacity, serial, duplicate_assignment, invalid_write_set, invalid_dependency, dependency_failed, aborted },
};

pub fn schedule(io: Io, row: anytype, width: u32, reason: []const u8) void {
    if (active) |*log| {
        const why = std.meta.stringToEnum(@FieldType(Schedule, "reason"), reason) orelse return;
        _ = log.append(io, .{ .phase = .schedule, .schedule = .{
            .index = @intCast(row.index),
            .wave = @intCast(row.wave),
            .width = width,
            .background = row.background,
            .shared_writer = row.claim.writer,
            .path_count = @intCast(row.claim.paths.len),
            .prerequisites = @intCast(row.dependencies.len),
            .reason = why,
        } }) catch return;
    }
}

pub const Receipt = struct {
    calls: u32,
    failed: u32,
    cancelled: u32,
    pending: u32,
    verified: bool,
    open_items: u32,
    health: @import("task_health.zig").Summary = .{},
};

pub fn classify(name: []const u8) Kind {
    if (eq(u8, name, "read_file")) return .read;
    if (eq(u8, name, "write_file")) return .write;
    if (eq(u8, name, "edit_file")) return .edit;
    if (eq(u8, name, "bash") or eq(u8, name, "shell")) return .shell;
    if (eq(u8, name, "workflow") or eq(u8, name, "subagent") or eq(u8, name, "subagent_resume")) return .delegate;
    if (eq(u8, name, "agent_output")) return .join;
    if (eq(u8, name, "eval")) return .verify;
    if (eq(u8, name, "attempt_completion")) return .completion;
    return .other;
}

pub fn digest(bytes: []const u8) [32]u8 {
    var buf: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &buf, .{});
    return buf;
}

pub const Log = struct {
    file: Io.File,
    key: [32]u8,
    epoch: Io.Timestamp,
    mutex: Io.Mutex = .init,
    seq: u32 = 0,
    broken: bool = false,

    pub fn open(io: Io, dir: Io.Dir, path: []const u8) !Log {
        var key: [32]u8 = undefined;
        io.random(&key);
        return .{
            .file = try dir.createFile(io, path, .{ .exclusive = true, .permissions = @import("credential_store.zig").private_file }),
            .key = key,
            .epoch = .now(io, .awake),
        };
    }

    fn token(self: *const Log, bytes: []const u8) u32 {
        var hash: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(bytes, &hash, .{ .key = self.key });
        return std.mem.readInt(u32, hash[0..4], .little) | 1;
    }

    fn worker(self: *const Log, id: ?[]const u8, sub: bool) u32 {
        return if (id) |raw| self.token(raw) else if (sub) 1 else 0;
    }

    pub fn append(self: *Log, io: Io, record: Record) !u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.broken) return error.JournalUnavailable;
        errdefer {
            self.broken = true;
            std.debug.print("graff: execution journal failed; inspect incomplete operations before retrying. Further tool dispatch blocked.\n", .{});
        }
        var row = record;
        self.seq = try std.math.add(u32, self.seq, 1);
        row.seq = self.seq;
        if (row.phase == .prepared) row.op = row.seq;
        row.t_ms = self.epoch.untilNow(io, .awake).toMilliseconds();
        var buf: [1024]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try std.json.Stringify.value(row, .{ .emit_null_optional_fields = false }, &w);
        try w.writeByte('\n');
        try self.file.writeStreamingAll(io, w.buffered());
        // A started record flushes its prepare before the tool may run.
        if (row.phase != .prepared) try self.file.sync(io);
        return row.op;
    }

    pub fn prepare(self: *Log, io: Io, gpa: std.mem.Allocator, call: tools.ToolCall, id: ?[]const u8, sub: bool) !u32 {
        const serialized = try std.json.Stringify.valueAlloc(gpa, call.input, .{});
        defer gpa.free(serialized);
        const kind = classify(call.name);
        const content = if (kind == .write) tools.strField(call.input, "content") else null;
        const op = try self.append(io, .{
            .phase = .prepared,
            .kind = kind,
            .worker = self.worker(id, sub),
            .input = self.token(serialized),
            .expected = if (content) |bytes| digest(bytes) else null,
        });
        return self.append(io, .{ .phase = .started, .op = op });
    }
};

// Set once before starting any workers, closed only after the last join.
var active: ?Log = null;

pub fn configure(init: std.process.Init) !void {
    const path = init.environ_map.get("GRAFF_JOURNAL") orelse return;
    if (path.len != 0) active = try Log.open(init.io, .cwd(), path);
}

pub fn close(io: Io) void {
    if (active) |*log| log.file.close(io);
    active = null;
}

pub fn startInline(agent: anytype, call: tools.ToolCall) !u32 {
    if (active) |*log| return log.prepare(agent.io, agent.gpa, call, agent.worker_id, agent.sub);
    return 0;
}

pub fn start(ctx: tools.ToolCtx, call: tools.ToolCall) !u32 {
    if (active) |*log| return log.prepare(ctx.io, ctx.gpa, call, ctx.worker_id, ctx.from_sub);
    return 0;
}

pub fn observed(io: Io, op: u32, result: anytype) void {
    if (op == 0) return;
    const outcome: Outcome = if (result.cancelled) .cancelled else if (result.pending) .pending else if (!result.is_error) .ok else if (std.mem.startsWith(u8, result.text, "write conflict:")) .conflict else .failed;
    if (active) |*log| _ = log.append(io, .{ .op = op, .phase = .observed, .outcome = outcome }) catch return;
}

pub fn delivered(io: Io, op: u32) void {
    if (op != 0) if (active) |*log| {
        _ = log.append(io, .{ .op = op, .phase = .delivered }) catch return;
    };
}

pub fn signal(io: Io, phase: Phase) void {
    if (active) |*log| _ = log.append(io, .{ .phase = phase }) catch return;
}

pub fn event(agent: anytype, phase: Phase, receipt: ?Receipt) void {
    if (active) |*log| _ = log.append(agent.io, .{ .phase = phase, .worker = log.worker(agent.worker_id, agent.sub), .receipt = receipt }) catch return;
}

pub fn batch(agent: anytype, results: []const tools.ExecResult) void {
    if (active == null) return;
    var receipt: Receipt = .{ .calls = @intCast(results.len), .failed = 0, .cancelled = 0, .pending = 0, .verified = agent.health.summary().verification == .verified, .open_items = @intCast(@import("goal_state.zig").openCount(agent.todos.items, if (agent.goal) |goal| goal.epoch else 0)) };
    for (results) |result| {
        if (result.cancelled) receipt.cancelled += 1 else if (result.pending) receipt.pending += 1 else if (result.is_error) receipt.failed += 1;
    }
    receipt.health = agent.health.summary();
    event(agent, .receipt, receipt);
}
