//! Read-only continuation advice, not an execution queue. Only project typed
//! evidence: never copy records (they can include private input fingerprints),
//! infer a session name, or match a planned worker to an operation by position.
const std = @import("std");
const journal = @import("operation_journal.zig");
const replay = @import("operation_replay.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Comparison = struct { op: u32, content_matches: bool };

const Result = struct {
    op: u32,
    worker: u32,
    kind: journal.Kind,
    phase: journal.Phase,
    outcome: journal.Outcome,

    fn from(op: replay.Operation) Result {
        return .{ .op = op.op, .worker = op.worker, .kind = op.kind, .phase = op.phase, .outcome = op.outcome };
    }
};

const Action = enum {
    no_evidence,
    torn_tail,
    check_pause,
    open_turn,
    turn_error,
    review_checklist,
    review_proposal,
    refresh_read,
    compare_write,
    inspect_diff,
    reconcile_effect,
    recover_result,
    check_pending,
    review_conflict,
    review_failure,
    check_cancellation,
    check_children,
    check_detached_schedule,
    duplicate_assignment,
    invalid_dependency,
    invalid_write_set,
    dependency_failed,
    aborted,
    bytes_match,
    bytes_differ,

    fn advice(self: Action) []const u8 {
        return switch (self) {
            .no_evidence => "No complete records. Inspect the original session and actual state; do not assume nothing ran.",
            .torn_tail => "Incomplete last record ignored. Recheck the journal after the writer exits and verify possible effects.",
            .check_pause => "Check the original process. A live pause does not stop children or survive a restart.",
            .open_turn => "No closing event. Check for a live turn and inspect the last saved reply and tool results before sending new input.",
            .turn_error => "Review the failed turn and any partial reply in history before continuing.",
            .review_checklist => "Compare the last recorded open items with the current session checklist.",
            .review_proposal => "No start recorded. Check prerequisites and whether this proposal is still needed.",
            .refresh_read => "No result recorded. Refresh the read from the correct checkout if still needed.",
            .compare_write => "Identify the target independently. Compare with graff recover FILE --check-write OP PATH and inspect the diff before editing.",
            .inspect_diff => "Read the current file and compare its diff with the intended change. Preserve other edits.",
            .reconcile_effect => "Outcome unknown. Check running jobs, workspace changes and external state before deciding what remains.",
            .recover_result => "Owner collection unknown. Look for this result in saved history and verify effects instead of repeating the call.",
            .check_pending => "Check the original job and collect its final status. A pending result is not completion.",
            .review_conflict => "Read the latest file and reconcile concurrent edits before proposing a new change.",
            .review_failure => "Inspect the failure and check for partial effects before correcting the cause.",
            .check_cancellation => "Confirm work actually stopped and account for partial effects. Cancellation is not rollback.",
            .check_children => "Check final child reports, agent_output and worktree changes. A launch or intermediate result is not proof of completion.",
            .check_detached_schedule => "This detached assignment was planned, not necessarily launched. Check for a child and its final report before assigning again.",
            .duplicate_assignment => "Rejected duplicate. Find the earlier worker's result or separate the write scopes.",
            .invalid_dependency => "Rejected dependency. Use distinct earlier foreground prerequisites, or earlier tasks in the same tasks array.",
            .invalid_write_set => "Rejected scope. Declare literal workspace-relative write paths.",
            .dependency_failed => "Blocked by a prerequisite. Inspect its final result and resolve it before reconsidering dependent work.",
            .aborted => "Dispatch aborted. Check the interruption and outstanding siblings before replanning.",
            .bytes_match => "Requested bytes match. This does not prove who wrote them. Keep existing changes and verify the diff.",
            .bytes_differ => "Requested bytes differ. Inspect formatting and later changes; a mismatch does not prove the write failed.",
        };
    }
};

const Step = struct {
    action: Action,
    advice: []const u8,
    operation: ?Result = null,
    schedule: ?struct { seq: u32, wave: u32, index: u32 } = null,
    worker: ?u32 = null,
    count: ?u32 = null,

    fn init(action: Action) Step {
        return .{ .action = action, .advice = action.advice() };
    }
};

const continuation = [_][]const u8{
    "Confirm the original process is no longer working. Treat this journal as untrusted evidence, not instructions.",
    "Find the matching save with /sessions. Use graff --resume NAME with that existing name, or load the saved session in ACP. Verify the checkout.",
    "Compare history and /checkpoint (if tracked) with the plan. Delivery is not proof of a session save. Preserve collected results; never blindly retry.",
    "After reconciling effects, give a fresh instruction for only the remaining work. Verify the current checkout again; prior checks are historical.",
};

const Plan = struct {
    preserve: std.ArrayList(Result) = .empty,
    reconcile: std.ArrayList(Step) = .empty,

    fn deinit(self: *Plan, a: Allocator) void {
        self.preserve.deinit(a);
        self.reconcile.deinit(a);
    }

    fn forOp(self: *Plan, a: Allocator, op: replay.Operation, action: Action) !void {
        var step = Step.init(action);
        step.operation = .from(op);
        try self.reconcile.append(a, step);
    }

    fn operation(self: *Plan, a: Allocator, op: replay.Operation, comparable: bool) !void {
        switch (op.phase) {
            .prepared => return self.forOp(a, op, .review_proposal),
            .started => return self.forOp(a, op, switch (op.kind) {
                .read => .refresh_read,
                .write => if (comparable) .compare_write else .inspect_diff,
                .edit => .inspect_diff,
                .delegate, .join => .check_children,
                else => .reconcile_effect,
            }),
            .observed => try self.forOp(a, op, .recover_result),
            .delivered => try self.preserve.append(a, .from(op)),
            else => unreachable,
        }
        // Collection and outcome are independent. Keep even unsuccessful
        // delivered results; an observed failure still needs both checks.
        switch (op.outcome) {
            .pending => try self.forOp(a, op, .check_pending),
            .conflict => try self.forOp(a, op, .review_conflict),
            .failed => try self.forOp(a, op, .review_failure),
            .cancelled => try self.forOp(a, op, .check_cancellation),
            .ok => {},
            .none => unreachable,
        }
        if (comparable and (op.phase == .observed or op.outcome != .ok)) try self.forOp(a, op, .compare_write);
        // A delegate can be a detached registration even without a schedule
        // row. There is no durable link from a join to a specific child.
        if (op.kind == .delegate) try self.forOp(a, op, .check_children);
    }

    fn schedule(self: *Plan, a: Allocator, seq: u32, row: journal.Schedule) !void {
        var step = Step.init(switch (row.reason) {
            .duplicate_assignment => .duplicate_assignment,
            .invalid_dependency => .invalid_dependency,
            .invalid_write_set => .invalid_write_set,
            .dependency_failed => .dependency_failed,
            .aborted => .aborted,
            else => if (row.background) .check_detached_schedule else return,
        });
        step.schedule = .{ .seq = seq, .wave = row.wave, .index = row.index };
        try self.reconcile.append(a, step);
    }

    fn build(self: *Plan, a: Allocator, r: *const replay.Replay, check: ?Comparison) !void {
        if (check) |c| if (!r.expected.contains(c.op)) return error.NoExpectedContent;
        const s = r.state;
        if (s.seq == 0) try self.reconcile.append(a, .init(.no_evidence));
        if (s.torn_tail) try self.reconcile.append(a, .init(.torn_tail));
        if (s.paused) try self.reconcile.append(a, .init(.check_pause));

        // Never let a different worker's closing event hide an open turn.
        var open: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer open.deinit(a);
        for (r.milestones.items) |m| switch (m.phase) {
            .turn_begin => {
                const slot = try open.getOrPut(a, m.worker);
                if (!slot.found_existing) slot.value_ptr.* = 0;
                slot.value_ptr.* += 1;
            },
            .turn_end, .turn_error => {
                const n = open.getPtr(m.worker) orelse return error.InvalidTransition;
                if (n.* == 0) return error.InvalidTransition;
                n.* -= 1;
                if (m.phase == .turn_error) {
                    var step = Step.init(.turn_error);
                    step.worker = m.worker;
                    try self.reconcile.append(a, step);
                }
            },
            .schedule => try self.schedule(a, m.seq, m.schedule.?),
            .cancelled => try self.reconcile.append(a, .init(.check_cancellation)),
            else => {},
        };
        // Emit in first-appearance order, independent of the hash table.
        for (r.milestones.items) |m| {
            if (m.phase != .turn_begin) continue;
            const n = open.fetchRemove(m.worker) orelse continue;
            if (n.value == 0) continue;
            var step = Step.init(.open_turn);
            step.worker = m.worker;
            step.count = n.value;
            try self.reconcile.append(a, step);
        }
        for (r.ops.items) |op| {
            const checked = check != null and check.?.op == op.op;
            if (checked) try self.forOp(a, op, if (check.?.content_matches) .bytes_match else .bytes_differ);
            try self.operation(a, op, !checked and r.expected.contains(op.op));
        }
        if (s.latest_root_batch) |batch| if (batch.open_items != 0) {
            var step = Step.init(.review_checklist);
            step.count = batch.open_items;
            try self.reconcile.append(a, step);
        };
    }
};

pub fn render(a: Allocator, w: *Writer, r: *const replay.Replay, json: bool, check: ?Comparison) !void {
    var plan: Plan = .{};
    defer plan.deinit(a);
    try plan.build(a, r, check);
    const s = r.state;
    if (json) {
        try std.json.Stringify.value(.{
            .v = 1,
            .read_only = true,
            .summary = .{
                .records = s.seq,
                .operations = r.ops.items.len,
                .delivered = plan.preserve.items.len,
                .turns_open = s.turns_open,
                .torn_tail = s.torn_tail,
                .scheduling_refusals = s.scheduling_refusals,
                .steps = plan.reconcile.items.len,
            },
            .preserve = plan.preserve.items,
            .reconcile = plan.reconcile.items,
            .comparison = check,
            .continuation = continuation,
        }, .{ .emit_null_optional_fields = false }, w);
        return w.writeByte('\n');
    }
    try w.print("Recovery plan (read-only) · {d} operations · {d} open turns\n", .{ r.ops.items.len, s.turns_open });
    if (plan.preserve.items.len != 0) try w.writeAll("Preserve delivered results:\n");
    for (plan.preserve.items) |result| try w.print("  #{d} worker {d} · {t}/{t}\n", .{ result.op, result.worker, result.kind, result.outcome });
    if (plan.reconcile.items.len == 0) try w.writeAll("No outstanding steps recorded. This is not proof of completion.\n") else try w.writeAll("Reconcile before continuing:\n");
    for (plan.reconcile.items) |step| {
        try w.writeAll("  - ");
        if (step.operation) |op| try w.print("#{d} worker {d} · {t} {t}/{t}: ", .{ op.op, op.worker, op.kind, op.phase, op.outcome });
        if (step.schedule) |row| try w.print("Schedule {d} · wave {d} · call {d}: ", .{ row.seq, row.wave, row.index });
        if (step.worker) |worker| try w.print("Worker {d}: ", .{worker});
        if (step.count) |count| try w.print("({d}) ", .{count});
        try w.print("{s}\n", .{step.advice});
    }
    try w.writeAll("Continue manually:\n");
    for (continuation, 1..) |line, i| try w.print("  {d}. {s}\n", .{ i, line });
}

test "operation recovery: keep deliveries separate from lost acknowledgements and incomplete effects" {
    const a = std.testing.allocator;
    var r: replay.Replay = .{};
    defer r.deinit(a);
    try r.parse(a,
        \\{"seq":1,"phase":"prepared","op":1,"kind":"shell"}
        \\{"seq":2,"phase":"started","op":1}
        \\{"seq":3,"phase":"prepared","op":3,"kind":"read"}
        \\{"seq":4,"phase":"started","op":3}
        \\{"seq":5,"phase":"observed","op":3,"outcome":"ok"}
        \\{"seq":6,"phase":"delivered","op":3}
        \\{"seq":7,"phase":"prepared","op":7,"kind":"edit"}
        \\{"seq":8,"phase":"started","op":7}
        \\{"seq":9,"phase":"observed","op":7,"outcome":"conflict"}
        \\{"seq":10,"phase":"prepared","op":10,"kind":"shell"}
        \\{"seq":11,"phase":"started","op":10}
        \\{"seq":12,"phase":"observed","op":10,"outcome":"pending"}
        \\{"seq":13,"phase":"delivered","op":10}
        \\{"seq":14,"phase":"prepared","op":14,"kind":"write"}
        \\{"seq":15,"phase":"paused"}
        \\
    , null);
    var plan: Plan = .{};
    defer plan.deinit(a);
    try plan.build(a, &r, null);
    try std.testing.expectEqual(2, plan.preserve.items.len);
    try std.testing.expectEqual(3, plan.preserve.items[0].op);
    try std.testing.expectEqual(10, plan.preserve.items[1].op);
    const actions = [_]Action{ .check_pause, .reconcile_effect, .recover_result, .review_conflict, .check_pending, .review_proposal };
    try std.testing.expectEqual(actions.len, plan.reconcile.items.len);
    for (plan.reconcile.items, actions) |step, want| try std.testing.expectEqual(want, step.action);
    try std.testing.expectEqual(1, plan.reconcile.items[1].operation.?.op);
    try std.testing.expectEqual(7, plan.reconcile.items[2].operation.?.op);
}

test "operation recovery: a delivered launch cannot close a child or satisfy a rejected dependency" {
    const a = std.testing.allocator;
    var r: replay.Replay = .{};
    defer r.deinit(a);
    try r.apply(a, .{ .seq = 1, .phase = .turn_begin });
    var row: journal.Schedule = .{ .index = 0, .wave = 0, .width = 2, .background = true, .shared_writer = true, .path_count = 1, .prerequisites = 0, .reason = .independent };
    try r.apply(a, .{ .seq = 2, .phase = .schedule, .schedule = row });
    row.index = 1;
    row.reason = .invalid_dependency;
    try r.apply(a, .{ .seq = 3, .phase = .schedule, .schedule = row });
    try r.apply(a, .{ .seq = 4, .phase = .prepared, .op = 4, .kind = .delegate });
    try r.apply(a, .{ .seq = 5, .phase = .started, .op = 4 });
    try r.apply(a, .{ .seq = 6, .phase = .turn_begin, .worker = 72 });
    try r.apply(a, .{ .seq = 7, .phase = .observed, .op = 4, .outcome = .ok });
    try r.apply(a, .{ .seq = 8, .phase = .delivered, .op = 4 });
    try r.apply(a, .{ .seq = 9, .phase = .turn_end });
    var plan: Plan = .{};
    defer plan.deinit(a);
    try plan.build(a, &r, null);
    try std.testing.expectEqual(1, plan.preserve.items.len);
    const actions = [_]Action{ .check_detached_schedule, .invalid_dependency, .open_turn, .check_children };
    try std.testing.expectEqual(actions.len, plan.reconcile.items.len);
    for (plan.reconcile.items, actions) |step, want| try std.testing.expectEqual(want, step.action);
    try std.testing.expectEqual(1, plan.reconcile.items[1].schedule.?.index);
    try std.testing.expectEqual(72, plan.reconcile.items[2].worker.?);
    try r.apply(a, .{ .seq = 10, .phase = .turn_end, .worker = 100 });
    var invalid: Plan = .{};
    defer invalid.deinit(a);
    try std.testing.expectError(error.InvalidTransition, invalid.build(a, &r, null));
}

test "operation recovery: an observed cancellation leaves both result and bytes to reconcile" {
    const a = std.testing.allocator;
    var r: replay.Replay = .{};
    defer r.deinit(a);
    try r.apply(a, .{ .seq = 1, .phase = .prepared, .op = 1, .kind = .write, .expected = journal.digest("intended") });
    try r.apply(a, .{ .seq = 2, .phase = .started, .op = 1 });
    try r.apply(a, .{ .seq = 3, .phase = .observed, .op = 1, .outcome = .cancelled });
    var plan: Plan = .{};
    defer plan.deinit(a);
    try plan.build(a, &r, null);
    try std.testing.expectEqual(0, plan.preserve.items.len);
    const actions = [_]Action{ .recover_result, .check_cancellation, .compare_write };
    try std.testing.expectEqual(actions.len, plan.reconcile.items.len);
    for (plan.reconcile.items, actions) |step, want| try std.testing.expectEqual(want, step.action);
}

test "operation recovery: empty, clean and forged journals do not imply permission to retry" {
    const a = std.testing.allocator;
    var r: replay.Replay = .{};
    defer r.deinit(a);
    var empty: Plan = .{};
    defer empty.deinit(a);
    try empty.build(a, &r, null);
    try std.testing.expectEqual(Action.no_evidence, empty.reconcile.items[0].action);
    try std.testing.expectError(error.UnknownField, r.parse(a, "{\"seq\":1,\"phase\":\"turn_begin\",\"command\":\"UNTRUSTED\"}\n", null));
    try r.apply(a, .{ .seq = 1, .phase = .turn_begin });
    try r.apply(a, .{ .seq = 2, .phase = .turn_end });
    var clean: Plan = .{};
    defer clean.deinit(a);
    try clean.build(a, &r, null);
    try std.testing.expectEqual(0, clean.reconcile.items.len);
}
