//! Deterministic offline reduction. Never imports a journal path into a tool,
//! executes recorded input, consults credentials or contacts a provider.
const std = @import("std");
const journal = @import("operation_journal.zig");
const recovery = @import("operation_recovery.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const Record = journal.Record;
const Recovery = enum { not_started, repeat_read, inspect_file, reconcile_effect, recover_result, check_pending, review_conflict, review_failure, check_cancellation, complete };
pub const Operation = struct {
    op: u32,
    worker: u32,
    kind: journal.Kind,
    input: ?u32,
    phase: journal.Phase = .prepared,
    outcome: journal.Outcome = .none,
    prepared_ms: i64,
    started_ms: ?i64 = null,
    observed_ms: ?i64 = null,
    delivered_ms: ?i64 = null,
    next: Recovery = .not_started,
};
const State = struct {
    seq: u32 = 0,
    elapsed_ms: i64 = 0,
    torn_tail: bool = false,
    active: u32 = 0,
    peak: u32 = 0,
    turns_open: u32 = 0,
    turn_errors: u32 = 0,
    model_requests: u32 = 0,
    model_errors: u32 = 0,
    conflicts: u32 = 0,
    scheduling_refusals: u32 = 0,
    failed: u32 = 0,
    pending: u32 = 0,
    cancelled: u32 = 0,
    paused: bool = false,
    paused_count: u32 = 0,
    latest_root_batch: ?journal.Receipt = null,
};

pub const Replay = struct {
    state: State = .{},
    ops: std.ArrayList(Operation) = .empty,
    indexes: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    expected: std.AutoHashMapUnmanaged(u32, [32]u8) = .empty,
    milestones: std.ArrayList(Record) = .empty,

    pub fn deinit(self: *Replay, a: Allocator) void {
        self.ops.deinit(a);
        self.indexes.deinit(a);
        self.expected.deinit(a);
        self.milestones.deinit(a);
    }

    pub fn apply(self: *Replay, a: Allocator, r: Record) !void {
        const s = &self.state;
        if (r.v != 1) return error.UnsupportedVersion;
        if (r.seq == 0 or s.seq != r.seq - 1 or r.t_ms < s.elapsed_ms) return error.OutOfOrder;
        if ((r.phase == .observed) != (r.outcome != .none) or (r.phase == .receipt) != (r.receipt != null)) return error.InvalidEvent;
        if ((r.phase == .schedule) != (r.schedule != null)) return error.InvalidEvent;
        if (r.phase != .prepared and (r.expected != null or r.input != null or r.kind != .other)) return error.InvalidEvent;
        switch (r.phase) {
            .prepared => {
                if (r.seq != r.op) return error.InvalidOperation;
                try self.indexes.put(a, r.op, self.ops.items.len);
                if (r.expected) |hash| {
                    if (r.kind != .write) return error.InvalidEvent;
                    try self.expected.put(a, r.op, hash);
                }
                try self.ops.append(a, .{ .op = r.op, .worker = r.worker, .kind = r.kind, .input = r.input, .prepared_ms = r.t_ms });
            },
            .started, .observed, .delivered => {
                const op = &self.ops.items[self.indexes.get(r.op) orelse return error.UnknownOperation];
                switch (r.phase) {
                    .started => {
                        if (op.phase != .prepared) return error.InvalidTransition;
                        op.started_ms = r.t_ms;
                        op.next = switch (op.kind) {
                            .read => .repeat_read,
                            .write, .edit => .inspect_file,
                            else => .reconcile_effect,
                        };
                        s.active += 1;
                        s.peak = @max(s.active, s.peak);
                    },
                    .observed => {
                        if (op.phase != .started) return error.InvalidTransition;
                        op.observed_ms = r.t_ms;
                        op.outcome = r.outcome;
                        op.next = .recover_result;
                        s.active -= 1;
                        switch (r.outcome) {
                            .pending => s.pending += 1,
                            .cancelled => s.cancelled += 1,
                            .failed => s.failed += 1,
                            .conflict => s.conflicts += 1,
                            else => {},
                        }
                    },
                    .delivered => {
                        if (op.phase != .observed) return error.InvalidTransition;
                        op.delivered_ms = r.t_ms;
                        op.next = switch (op.outcome) {
                            .pending => .check_pending,
                            .conflict => .review_conflict,
                            .failed => .review_failure,
                            .cancelled => .check_cancellation,
                            .ok => .complete,
                            .none => unreachable,
                        };
                    },
                    else => unreachable,
                }
                op.phase = r.phase;
            },
            else => {
                if (r.op != 0) return error.InvalidEvent;
                try self.milestones.append(a, r);
                switch (r.phase) {
                    .turn_begin => s.turns_open += 1,
                    .turn_end, .turn_error => {
                        if (s.turns_open == 0) return error.InvalidTransition;
                        s.turns_open -= 1;
                        if (r.phase == .turn_error) s.turn_errors += 1;
                    },
                    .schedule => switch (r.schedule.?.reason) {
                        .duplicate_assignment, .invalid_dependency, .dependency_failed, .invalid_write_set => s.scheduling_refusals += 1,
                        else => {},
                    },
                    .model_request => s.model_requests += 1,
                    .model_error => s.model_errors += 1,
                    .receipt => if (r.worker == 0) {
                        s.latest_root_batch = r.receipt;
                    },
                    .paused => {
                        s.paused = true;
                        s.paused_count += 1;
                    },
                    .resumed, .cancelled => s.paused = false,
                    else => {},
                }
            },
        }
        s.seq = r.seq;
        s.elapsed_ms = r.t_ms;
    }

    pub fn parse(self: *Replay, a: Allocator, data: []const u8, until: ?u32) !void {
        var rows = std.mem.splitScalar(u8, data, '\n');
        while (rows.next()) |line| {
            if (self.state.seq == until) return;
            if (rows.peek() == null) {
                self.state.torn_tail = line.len != 0;
                break;
            }
            if (line.len > 1024) return error.OversizeRecord;
            const parsed = try std.json.parseFromSlice(Record, a, line, .{});
            defer parsed.deinit();
            try self.apply(a, parsed.value);
        }
        if (until != null and until != self.state.seq) return error.SequenceNotFound;
    }

    /// The target must always come from explicit CLI input, never a record.
    pub fn checkWrite(self: *const Replay, io: Io, a: Allocator, dir: Io.Dir, op: u32, path: []const u8) !bool {
        const expected = self.expected.get(op) orelse return error.NoExpectedContent;
        const bytes = try dir.readFileAlloc(io, path, a, .limited(64 << 20));
        defer a.free(bytes);
        const actual = journal.digest(bytes);
        return eq(u8, &expected, &actual);
    }

    fn render(self: *const Replay, w: *Io.Writer, format: Format, match: ?bool) !void {
        if (format == .issue) return issueDraft(w, self);
        if (format == .json) {
            try std.json.Stringify.value(.{ .v = 1, .summary = self.state, .operations = self.ops.items, .milestones = self.milestones.items, .content_matches = match }, .{ .emit_null_optional_fields = false }, w);
            return w.writeByte('\n');
        }
        const s = self.state;
        try w.print("{d} operations · peak {d} in flight · {d} open turns · {d} request errors · {d} conflicts\n", .{ self.ops.items.len, s.peak, s.turns_open, s.model_errors, s.conflicts });
        if (s.torn_tail) try w.writeAll("Incomplete final record ignored. Verify effects before retrying.\n");
        for (self.milestones.items) |m| if (m.schedule) |plan| {
            try w.print("Wave {d}: call {d} · {t} · {d} prerequisite(s)\n", .{ plan.wave, plan.index, plan.reason, plan.prerequisites });
        };
        for (self.ops.items) |op| try w.print("#{d}  worker {d}  {t}  {t}/{t}  → {t}\n", .{ op.op, op.worker, op.kind, op.phase, op.outcome, op.next });
        if (s.latest_root_batch) |r| try w.print("Last root batch: {d} calls · {d} failed · {d} open items · eval verified: {}\n", .{ r.calls, r.failed, r.open_items, r.verified });
        if (match) |same| try w.print("Requested bytes match: {} (not proof of who wrote them)\n", .{same});
    }
};

const Format = enum { human, json, issue };

fn issueDraft(w: *Io.Writer, replay: *const Replay) !void {
    // Only fixed strings. The replaying binary may not be the original binary.
    const s = replay.state;
    const symptom: []const u8 = if (s.scheduling_refusals != 0) "A worker assignment was rejected before dispatch." else if (s.conflicts != 0) "Parallel workers encountered a write conflict." else if (s.torn_tail or s.active != 0) "An operation has an uncertain outcome after interruption." else if (s.model_errors != 0) "A turn encountered a request failure." else if (s.failed != 0) "A tool reported failure." else "[Describe the unexpected behavior; no failure inferred.]";
    try w.writeAll("**graff:** [affected version] (latest: [verify])\n**CodeGraff app:** [version or not used]\n**Surface:** [affected surface]\n**Platform:** [OS and architecture]\n\n## Symptom\n");
    try w.writeAll(symptom);
    try w.writeAll("\n\n## Repro\n[Minimal synthetic steps on the latest release.]\n\n## Root cause\n[If known, cite tag or commit:path:line. Otherwise remove this section.]\n\n## Fix\n[Expected behavior.]\n");
}

const replay_usage = "graff replay FILE [--json | --issue] [--until SEQ] [--check-write OP FILE]\n";
const recover_usage =
    "graff recover FILE [--json] [--check-write OP PATH]\n" ++
    "Plan recovery offline. Nothing is run, retried or resumed.\n" ++
    "--check-write compares a write_file request with a file you choose; it cannot prove execution.\n";

pub fn maybeRun(init: std.process.Init) !bool {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return false;
    const recover = eq(u8, args[1], "recover");
    if (!recover and !eq(u8, args[1], "replay")) return false;
    const usage: []const u8 = if (recover) recover_usage else replay_usage;
    var buf: [16384]u8 = undefined;
    var stream = Io.File.stdout().writerStreaming(init.io, &buf);
    if (args.len == 2 or eq(u8, args[2], "--help") or eq(u8, args[2], "-h")) {
        try stream.interface.writeAll(usage);
    } else runCommand(init.io, init.gpa, .cwd(), &stream.interface, args, recover) catch |err| switch (err) {
        error.BadArguments => std.process.fatal("{s}", .{usage}),
        else => return err,
    };
    try stream.interface.flush();
    return true;
}

fn runCommand(io: Io, a: Allocator, dir: Io.Dir, w: *Io.Writer, args: []const []const u8, recover: bool) !void {
    var format: Format = .human;
    var until: ?u32 = null;
    var check: ?u32 = null;
    var path: []const u8 = "";
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (eq(u8, flag, "--json") and format == .human) {
            format = .json;
        } else if (!recover and eq(u8, flag, "--issue") and format == .human) {
            format = .issue;
        } else if (!recover and eq(u8, flag, "--until") and i + 1 < args.len) {
            i += 1;
            until = try std.fmt.parseInt(u32, args[i], 10);
        } else if (eq(u8, flag, "--check-write") and check == null and i + 2 < args.len) {
            check = try std.fmt.parseInt(u32, args[i + 1], 10);
            path = args[i + 2];
            i += 2;
        } else return error.BadArguments;
    }
    var replay: Replay = .{};
    defer replay.deinit(a);
    {
        const data = try dir.readFileAlloc(io, args[2], a, .limited(64 << 20));
        defer a.free(data);
        try replay.parse(a, data, until);
    }
    const comparison: ?recovery.Comparison = if (check) |op| .{ .op = op, .content_matches = try replay.checkWrite(io, a, dir, op, path) } else null;
    if (recover) return recovery.render(a, w, &replay, format == .json, comparison);
    try replay.render(w, format, if (comparison) |c| c.content_matches else null);
}

test "operation replay: interruption, no private payload in handoff or issue" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log = try journal.Log.open(io, tmp.dir, "ops");
    defer log.file.close(io);
    try std.testing.expectError(error.PathAlreadyExists, journal.Log.open(io, tmp.dir, "ops"));
    const parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"path\":\"SECRET_PATH\",\"content\":\"SECRET_DATA\"}", .{});
    defer parsed.deinit();
    const id = try log.prepare(io, a, .{ .name = "write_file", .input = parsed.value, .id = "SECRET_CALL" }, "SECRET_WORKER", true);
    _ = try log.append(io, .{ .phase = .observed, .op = id, .outcome = .ok });
    try log.file.writeStreamingAll(io, "{\"seq\":");
    const bytes = try tmp.dir.readFileAlloc(io, "ops", a, .limited(4096));
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "SECRET") == null);
    var replay = Replay{};
    defer replay.deinit(a);
    try replay.parse(a, bytes, null);
    try std.testing.expect(replay.state.torn_tail);
    try std.testing.expectEqual(Recovery.recover_result, replay.ops.items[0].next);
    try std.testing.expectEqual(journal.digest("SECRET_DATA"), replay.expected.get(id).?);
    for ([_]Format{ .json, .human, .issue }) |format| {
        var buf: [2048]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try replay.render(&w, format, null);
        for ([_][]const u8{ "SECRET", "\"expected\"" }) |value| try std.testing.expect(std.mem.indexOf(u8, w.buffered(), value) == null);
    }
    var earlier = Replay{};
    defer earlier.deinit(a);
    try earlier.parse(a, bytes, 2);
    try std.testing.expectEqual(Recovery.inspect_file, earlier.ops.items[0].next);
    try std.testing.expectError(error.InvalidTransition, earlier.apply(a, .{ .phase = .started, .seq = 3, .op = id, .t_ms = earlier.state.elapsed_ms }));
    try std.testing.expectError(error.OutOfOrder, earlier.apply(a, .{ .phase = .delivered, .seq = 4, .op = id }));
}

test "operation recovery: compare only an explicit file and never export private evidence" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first: Record = .{ .phase = .prepared, .kind = .write, .seq = 1, .op = 1, .input = 987654321, .expected = journal.digest("PRIVATE_BYTES") };
    var data: [2048]u8 = undefined;
    var journal_writer = Io.Writer.fixed(&data);
    try std.json.Stringify.value(first, .{ .emit_null_optional_fields = false }, &journal_writer);
    try journal_writer.writeAll("\n{\"seq\":2,\"phase\":\"started\",\"op\":1}\n{\"PRIVATE_TORN");
    try tmp.dir.writeFile(io, .{ .sub_path = "PRIVATE_LOG", .data = journal_writer.buffered() });
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const base = [_][]const u8{ "graff", "recover", "PRIVATE_LOG" };
    try std.testing.expectError(error.BadArguments, runCommand(io, a, tmp.dir, &w, &(base ++ .{ "--until", "1" }), true));
    try std.testing.expectError(error.BadArguments, runCommand(io, a, tmp.dir, &w, &(base ++ .{"--issue"}), true));
    try std.testing.expectError(error.NoExpectedContent, runCommand(io, a, tmp.dir, &w, &(base ++ .{ "--check-write", "3", "missing" }), true));
    try runCommand(io, a, tmp.dir, &w, &base, true);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "--check-write") != null);
    for ([_]bool{ true, false }) |same| {
        const bytes = if (same) @as([]const u8, "PRIVATE_BYTES") else "PRIVATE_LATER";
        try tmp.dir.writeFile(io, .{ .sub_path = "PRIVATE_PATH", .data = bytes });
        for ([_]bool{ true, false }) |json| {
            w = .fixed(&buf);
            const args = base ++ .{ "--check-write", "1", "PRIVATE_PATH", "--json" };
            try runCommand(io, a, tmp.dir, &w, args[0 .. args.len - @as(usize, @intFromBool(!json))], true);
            for ([_][]const u8{ "PRIVATE", "987654321", "\"expected\"", "\"input\"" }) |secret| try std.testing.expect(std.mem.indexOf(u8, w.buffered(), secret) == null);
            try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "graff --resume NAME") != null);
            if (json) {
                const parsed = try std.json.parseFromSlice(std.json.Value, a, w.buffered(), .{});
                defer parsed.deinit();
                const report = parsed.value.object;
                try std.testing.expect(report.get("read_only").?.bool);
                try std.testing.expectEqual(same, report.get("comparison").?.object.get("content_matches").?.bool);
                try std.testing.expect(report.get("summary").?.object.get("torn_tail").?.bool);
                try std.testing.expectEqual(0, report.get("preserve").?.array.items.len);
                try std.testing.expect(report.get("reconcile").?.array.items.len >= 2);
            }
        }
        const after = try tmp.dir.readFileAlloc(io, "PRIVATE_PATH", a, .limited(100));
        defer a.free(after);
        try std.testing.expectEqualStrings(bytes, after);
    }
}

test "operation replay: seeded crash, cancellation, retry, lost ack and interrupted stream" {
    var random = std.Random.DefaultPrng.init(0x8421);
    const rng = random.random();
    const a = std.testing.allocator;
    for (0..10000) |_| {
        var r: Replay = .{};
        defer r.deinit(a);
        try r.apply(a, .{ .seq = 1, .phase = .turn_begin });
        try r.apply(a, .{ .seq = 2, .phase = .model_request });
        if (rng.boolean()) {
            try r.apply(a, .{ .seq = 3, .phase = .model_error });
            try r.apply(a, .{ .seq = 4, .phase = .model_request });
        }
        const width = rng.intRangeAtMost(u32, 2, 8);
        var ids: [8]u32 = undefined;
        for (0..width) |i| {
            const id = r.state.seq + 1;
            ids[i] = id;
            try r.apply(a, .{ .seq = id, .phase = .prepared, .op = id, .worker = @intCast(i), .kind = .shell });
            try r.apply(a, .{ .seq = id + 1, .phase = .started, .op = id });
        }
        rng.shuffle(u32, ids[0..width]);
        const completed = rng.intRangeAtMost(u32, 0, width);
        var unacked: usize = 0;
        for (ids[0..completed]) |id| {
            try r.apply(a, .{ .seq = r.state.seq + 1, .phase = .observed, .op = id, .outcome = if (rng.boolean()) .ok else .cancelled });
            if (rng.boolean()) {
                try r.apply(a, .{ .seq = r.state.seq + 1, .phase = .delivered, .op = id });
            } else unacked += 1;
        }
        try std.testing.expectEqual(width, r.state.peak);
        try std.testing.expectEqual(width - completed, r.state.active);
        var unknown: usize = 0;
        for (r.ops.items) |op| switch (op.next) {
            .reconcile_effect => unknown += 1,
            .recover_result => unacked -= 1,
            .complete, .check_cancellation => {},
            else => return error.UnsafeRecovery,
        };
        try std.testing.expectEqual(0, unacked);
        try std.testing.expectEqual(width - completed, unknown);
    }
}
