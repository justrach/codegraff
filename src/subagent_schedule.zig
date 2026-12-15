//! Plan before the first external worker launches, not in a post-join report.
//! A wave is a set of independent tool calls. The existing batch executor
//! still owns cancellation, hooks, result slots, journals and all joins.
const std = @import("std");
const tools = @import("tools.zig");
const Agent = @import("agent.zig").Agent;
const writes = @import("subagent_writes.zig");
const admission = @import("subagent_admission.zig");
const fleet = @import("fleet.zig");
const spawn = @import("subagent_spawn.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Call = tools.ToolCall;
const Result = tools.ExecResult;

const Issue = enum {
    duplicate_assignment,
    invalid_write_set,
    invalid_dependency,
    dependency_failed,
    aborted,

    fn message(issue: Issue) []const u8 {
        return switch (issue) {
            .duplicate_assignment => "subagent not started: duplicate writable shared assignment in this batch; use the earlier worker or declare disjoint write_set paths",
            .invalid_write_set => writes.invalid,
            .invalid_dependency => "subagent not started: depends_on must list unique descriptions of earlier foreground siblings in this batch (set run_in_background:false on prerequisites)",
            .dependency_failed => "subagent not started: a required sibling failed, was cancelled, or did not finish successfully",
            .aborted => @import("agent_tool_batch.zig").skipped_text,
        };
    }
};

const Row = struct {
    index: usize,
    worker: bool,
    background: bool = false,
    claim: writes.Claim = .{},
    prompt: []const u8 = "",
    scope: []const u8 = "",
    description: []const u8 = "",
    dependencies: []const usize = &.{}, // original result indices
    wave: usize = 0,
    reason: enum { independent, overlap, dependency, capacity, serial } = .independent,
    issue: ?Issue = null,

    fn after(row: *Row, prior: Row, reason: @TypeOf(row.reason)) void {
        if (row.wave <= prior.wave) {
            row.wave = prior.wave + 1;
            row.reason = reason;
        }
    }

    fn record(row: Row, ctx: tools.ToolCtx, width: u32, member: bool) void {
        const reason = if (row.issue) |issue| @tagName(issue) else @tagName(row.reason);
        @import("operation_journal.zig").schedule(ctx.io, row, width, reason);
        if (ctx.tracer) |tr| tr.write(.{
            .t = tr.elapsedMs(),
            .ev = "subagent_schedule",
            .call_seq = if (member) ctx.call_seq else row.index,
            .member = if (member) row.index else @as(?usize, null),
            .wave = row.wave,
            .width = width,
            .background = row.background,
            .shared_writer = row.claim.writer,
            .declared_paths = row.claim.paths.len,
            .depends_on = row.dependencies,
            .reason = reason,
        });
    }

    fn dependenciesMet(row: Row, results: []const Result) bool {
        for (row.dependencies) |i| {
            const r = results[i];
            if (r.is_error or r.cancelled or r.pending or r.not_started) return false;
        }
        return true;
    }
};

fn sameWords(a: []const u8, b: []const u8) bool {
    var left = std.mem.tokenizeAny(u8, a, " \t\r\n");
    var right = std.mem.tokenizeAny(u8, b, " \t\r\n");
    while (left.next()) |word| {
        if (!std.ascii.eqlIgnoreCase(word, right.next() orelse return false)) return false;
    }
    return right.next() == null;
}

/// Only backward edges, hence no cycles. A detached receipt is not a result
/// and can never satisfy a success dependency.
fn dependencies(arena: Allocator, row: *Row, prior: []const Row, field: Value, member: bool) !bool {
    if (field != .array or field.array.items.len == 0 or field.array.items.len > spawn.max_live) return false;
    const ids = try arena.alloc(usize, field.array.items.len);
    for (field.array.items, ids, 0..) |name, *id, k| {
        if (name != .string or std.mem.trim(u8, name.string, " \r\n\t").len == 0) return false;
        var found: ?Row = null;
        for (prior) |other| {
            if (!other.worker or !std.mem.eql(u8, name.string, other.description)) continue;
            if (found != null or (other.background and !member)) return false;
            found = other;
        }
        const parent = found orelse return false;
        if (std.mem.indexOfScalar(usize, ids[0..k], parent.index) != null) return false;
        id.* = parent.index;
        row.after(parent, .dependency);
    }
    row.dependencies = ids;
    return true;
}

fn prepare(arena: Allocator, row: *Row, input: Value, prior: []const Row, interactive: bool, member: bool) !void {
    if (input != .object) return; // native validation supplies the tool error
    const obj = input.object;
    if (obj.contains("tasks")) {
        row.background = true; // the envelope is never a successful scalar prerequisite
        return; // preflight the effective briefs inside subagent_batch
    }
    row.description = tools.json_args.str(obj, "description") orelse "";
    row.background = spawn.detached(interactive, input);
    row.prompt = tools.json_args.str(obj, "prompt") orelse "";
    row.scope = tools.json_args.str(obj, "scope") orelse "";
    const paths = writes.parse(arena, obj.get("write_set")) catch |err| switch (err) {
        error.InvalidWriteSet => {
            row.issue = .invalid_write_set;
            return;
        },
        else => return err,
    };
    if (obj.get("depends_on")) |deps| {
        if (!try dependencies(arena, row, prior, deps, member)) {
            row.issue = .invalid_dependency;
            return;
        }
    }
    const brief = @import("subagent_brief.zig").fromInput(arena, obj);
    row.claim = writes.Claim.init(null, fleet.resolveNiche(obj), fleet.resolveIsolation(obj), fleet.resolveIsolationFallback(obj), brief.text, paths);
    for (prior) |other| {
        if (other.issue != null or !row.claim.writer or !other.claim.writer) continue;
        const overlap = row.claim.conflicts(other.claim);
        if ((overlap or (row.claim.paths.len == 0 and other.claim.paths.len == 0)) and row.prompt.len != 0 and sameWords(row.prompt, other.prompt) and sameWords(row.scope, other.scope)) {
            row.issue = .duplicate_assignment;
            return;
        }
        if (overlap) row.after(other, .overlap);
    }
}

/// A tasks envelope always registers background jobs. Resolve labels only
/// inside this call, then bind actual handles as the earlier jobs register.
/// Never mutate the provider's input or trust a model-supplied job ID.
pub const Members = struct {
    rows: []const Row,

    pub fn refusal(self: Members) ?[]const u8 {
        for (self.rows) |row| if (row.issue) |issue| return switch (issue) {
            .invalid_dependency => "subagent batch: depends_on must list unique descriptions of earlier tasks in this array; no agents started",
            else => issue.message(),
        };
        return null;
    }

    pub fn bind(self: Members, input: *Value, ids: []const u32) void {
        const refs = self.rows[ids.len].dependencies;
        if (refs.len == 0) return;
        const values = input.object.getPtr("depends_on").?.array.items;
        for (values, refs) |*value, index| value.* = .{ .integer = ids[index] };
    }
};

pub fn members(arena: Allocator, ctx: tools.ToolCtx, inputs: []Value) !Members {
    const rows = try arena.alloc(Row, inputs.len);
    const width = admission.width(ctx);
    for (inputs, rows, 0..) |*input, *row, i| {
        row.* = .{ .index = i, .worker = true };
        try prepare(arena, row, input.*, rows[0..i], true, true);
        row.record(ctx, width, true);
        if (row.issue != null) return .{ .rows = rows[0 .. i + 1] };
        if (row.dependencies.len > 0) {
            const field = input.object.getPtr("depends_on").?;
            var refs = std.json.Array.init(arena);
            try refs.appendSlice(field.array.items);
            field.* = .{ .array = refs };
        }
    }
    return .{ .rows = rows };
}

/// Earliest feasible wave, *not* contiguous chunks. A blocked writer does
/// not hold up unrelated work later in the batch. Mixed mutating tool
/// batches keep the executor's strict source order.
fn plan(arena: Allocator, calls: []const Call, indices: []const usize, serial: bool, interactive: bool, width: u32) ![]Row {
    const rows = try arena.alloc(Row, indices.len);
    const counts = try arena.alloc(usize, indices.len);
    @memset(counts, 0);
    var last: usize = 0;
    for (indices, rows, 0..) |i, *row, n| {
        const call = calls[i];
        row.* = .{ .index = i, .worker = std.mem.eql(u8, call.name, "subagent") };
        if (row.worker) try prepare(arena, row, call.input, rows[0..n], interactive, false);
        if (row.issue != null) continue;
        if (serial and last > row.wave) {
            row.wave = last;
            row.reason = .serial;
        }
        if (row.worker) {
            while (counts[row.wave] >= width) : (row.wave += 1) row.reason = .capacity;
            counts[row.wave] += 1;
        }
        last = row.wave;
    }
    return rows;
}

fn reject(self: *Agent, call: Call, result: *Result, issue: Issue) void {
    self.emitToolRejected(call, @tagName(issue), issue.message());
    result.* = .{ .text = issue.message(), .is_error = true, .cancelled = issue == .aborted, .not_started = true };
}

pub fn run(self: *Agent, ctx: tools.ToolCtx, calls: []const Call, indices: []const usize, results: []Result, serial: bool, comptime runSerial: anytype, comptime runParallel: anytype) !void {
    for (indices) |i| {
        if (std.mem.eql(u8, calls[i].name, "subagent")) break;
    } else {
        if (serial) return runSerial(self, ctx, calls, indices, results);
        return runParallel(self, ctx, calls, indices, results);
    }
    var scratch = std.heap.ArenaAllocator.init(ctx.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const width = admission.width(ctx);
    const rows = try plan(arena, calls, indices, serial, ctx.interactive_children, width);
    const ready = try arena.alloc(usize, rows.len);
    var last: usize = 0;
    for (rows) |row| {
        if (row.worker) row.record(ctx, width, false);
        if (row.issue) |issue| reject(self, calls[row.index], &results[row.index], issue) else last = @max(last, row.wave);
    }
    for (0..last + 1) |wave| {
        var n: usize = 0;
        for (rows) |row| {
            if (row.wave != wave or row.issue != null) continue;
            if (@import("agent_interrupt.zig").foregroundInterrupted(self)) {
                reject(self, calls[row.index], &results[row.index], .aborted);
            } else if (!row.dependenciesMet(results)) {
                @import("operation_journal.zig").schedule(ctx.io, row, width, "dependency_failed");
                reject(self, calls[row.index], &results[row.index], .dependency_failed);
            } else {
                ready[n] = row.index;
                n += 1;
            }
        }
        if (n == 0) continue;
        if (serial) try runSerial(self, ctx, calls, ready[0..n], results) else try runParallel(self, ctx, calls, ready[0..n], results);
    }
}
