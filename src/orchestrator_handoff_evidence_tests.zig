//! #1994: an orchestrator hand-off is credited only when the executor acted on
//! the plan. The planner hands off through the real `exit_plan_mode` handler;
//! the executor phase is scripted, and its tool calls are counted the way the
//! tool gate counts them (`tool_calls_this_turn`, per user turn).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const main_mod = @import("main.zig");
const Agent = @import("agent.zig").Agent;
const Keys = @import("provider.zig").Keys;
const orchestrator = @import("orchestrator_mode.zig");
const orchestrator_turn = @import("orchestrator_turn.zig");
const orch = @import("orchestration_policy.zig");
const orch_rows = @import("orchestration_rows.zig");
const named_work = @import("named_work.zig");
const mainloop_trace = @import("mainloop_trace.zig");
const trace = @import("trace.zig");
const testAgentFor = @import("agent_request_body_responses.zig").testAgentFor;

const task = "Revert the timeout change in src/foo.zig and run zig build test to verify it";
const plan =
    \\1. In src/foo.zig restore `timeout_ms = 30_000`.
    \\2. Run `zig build test` and confirm it passes.
;
const no_change = "I did not make the change.";

const Saved = struct {
    mode: orchestrator.Mode,
    phase: orchestrator.Phase,
    handoff: bool,
    executor_seat: bool,
    plan: ?[]const u8,
    reason: ?[]const u8,
    replan_exhausted: bool,
    plan_mode: bool,
    arms: []const orch.ArmObs,
    traj: ?*trace.Trajectory,
    unexecuted: bool,

    fn save() Saved {
        return .{
            .mode = orchestrator.g_mode,
            .phase = orchestrator.g_phase,
            .handoff = orchestrator.handoff_active,
            .executor_seat = orchestrator.g_executor_seat,
            .plan = orchestrator.g_handoff_plan,
            .reason = orchestrator.g_replan_reason,
            .replan_exhausted = orchestrator.g_replan_exhausted,
            .plan_mode = main_mod.plan_mode,
            .arms = orch.g_arms,
            .traj = trace.g_traj,
            .unexecuted = orchestrator.g_handoff_unexecuted,
        };
    }

    fn restore(self: Saved) void {
        orchestrator.g_mode = self.mode;
        orchestrator.g_phase = self.phase;
        orchestrator.handoff_active = self.handoff;
        orchestrator.g_executor_seat = self.executor_seat;
        orchestrator.g_handoff_plan = self.plan;
        orchestrator.g_replan_reason = self.reason;
        orchestrator.g_replan_exhausted = self.replan_exhausted;
        main_mod.plan_mode = self.plan_mode;
        orch.g_arms = self.arms;
        trace.g_traj = self.traj;
        orchestrator.g_handoff_unexecuted = self.unexecuted;
        orch_rows.clearPending();
    }
};

const Exec = enum { text_only, edit_and_verify, verified_noop, pause, denied, replan_then_edit, replan_then_text };

const Script = struct {
    var exec: Exec = .text_only;
    var hands_off: bool = true;
    var exec_passes: usize = 0;

    fn runPhase(root: *Agent, _: *Keys, a: Allocator, _: ?*Io.Writer) anyerror![]const u8 {
        root.yielded = null; // runTurn clears it at the start of every phase
        if (main_mod.plan_mode) {
            root.tool_calls_this_turn += 2; // read-only investigation: read_file, grep
            if (!hands_off) return "This is a question; no edits are needed.";
            var input: std.json.ObjectMap = .empty;
            try input.put(a, "plan", .{ .string = plan });
            const r = try orchestrator.handleMeta(root, .{ .id = "p1", .name = orchestrator.exit_tool_name, .input = .{ .object = input } });
            try std.testing.expect(!r.is_error);
            return "planned";
        }
        exec_passes += 1;
        const replans = exec == .replan_then_edit or exec == .replan_then_text;
        if (replans and exec_passes == 1) {
            root.tool_calls_this_turn += 1; // the gate counts enter_plan_mode like any call
            var input: std.json.ObjectMap = .empty;
            try input.put(a, "reason", .{ .string = "src/foo.zig has no timeout_ms" });
            const r = try orchestrator.handleMeta(root, .{ .id = "e1", .name = orchestrator.enter_tool_name, .input = .{ .object = input } });
            try std.testing.expect(!r.is_error);
            return "escalated";
        }
        switch (exec) {
            .text_only, .replan_then_text => return no_change,
            .edit_and_verify, .replan_then_edit => {
                root.tool_calls_this_turn += 2; // edit_file, then shell `zig build test`
                return "Restored the timeout; zig build test passes.";
            },
            .verified_noop => {
                root.tool_calls_this_turn += 2; // read_file, then shell `zig build test`
                return "The timeout is already 30_000 and zig build test passes; nothing to change.";
            },
            .pause => {
                root.yielded = "Which timeout should I restore?"; // yield_turn, uncounted by the gate
                return "Which timeout should I restore?";
            },
            .denied => {
                root.tool_calls_this_turn += 1; // the gate counts the call before permission refuses it
                return "The edit was denied, so nothing changed.";
            },
        }
    }
};

const Recorded = struct {
    text: []const u8,
    score: ?f64 = null,
    landed: bool = false,
    executed: bool = false,
    verified: bool = false,
    success: bool = false,
};

const Harness = struct {
    rows: Io.Writer.Allocating,
    events: Io.Writer.Allocating,
    trajectory: trace.Trajectory,
    tracer: trace.Tracer,
    prev_turn: u64 = 0,
    prev_fp: [16]u8 = @splat(0),

    fn init(self: *Harness) void {
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        self.* = .{
            .rows = .init(gpa),
            .events = .init(gpa),
            .trajectory = .{ .io = io, .gpa = gpa, .out = null, .start = Io.Timestamp.now(io, .awake) },
            .tracer = .{ .io = io, .gpa = gpa, .out = null, .start = Io.Timestamp.now(io, .awake) },
        };
        self.trajectory.out = &self.rows.writer;
        self.tracer.out = &self.events.writer;
        trace.g_traj = &self.trajectory;
    }

    fn deinit(self: *Harness) void {
        self.trajectory.deinit();
        self.rows.deinit();
        self.events.deinit();
    }

    /// One user turn the way mainloop drives it: reset the per-turn counters,
    /// run the orchestrator, record the turn's outcome.
    fn turn(self: *Harness, root: *Agent, a: Allocator, exec: Exec) !Recorded {
        var keys: Keys = .{ .values = @splat(null) };
        self.rows.clearRetainingCapacity();
        self.events.clearRetainingCapacity();
        Script.exec = exec;
        Script.exec_passes = 0;
        root.tracer = &self.tracer;
        root.tool_calls_this_turn = 0;
        try root.messages.append(try named_work.responsesUserMessage(a, task));
        const before = mainloop_trace.begin(root, std.testing.io);
        const started = Io.Timestamp.now(std.testing.io, .awake);
        const result = orchestrator_turn.run(root, &keys, a, null, &Script.runPhase);
        mainloop_trace.record(root, std.testing.io, a, task, 0, started, result, 0, before, &self.prev_turn, &self.prev_fp);
        var rec: Recorded = .{ .text = try result };
        try root.messages.append(try @import("messages.zig").textMessage(a, "assistant", rec.text));

        var rows = std.mem.tokenizeScalar(u8, self.rows.writer.buffered(), '\n');
        while (rows.next()) |line| {
            const v = try std.json.parseFromSliceLeaky(Value, a, line, .{});
            const kind = v.object.get("kind") orelse continue;
            if (kind != .string or !std.mem.eql(u8, kind.string, "orch_outcome")) continue;
            const s = v.object.get("score").?;
            rec.score = switch (s) {
                .float => |f| f,
                .integer => |i| @floatFromInt(i),
                else => return error.TestUnexpectedResult,
            };
            rec.landed = v.object.get("landed").?.bool;
        }
        var events = std.mem.tokenizeScalar(u8, self.events.writer.buffered(), '\n');
        var seen = false;
        while (events.next()) |line| {
            const v = try std.json.parseFromSliceLeaky(Value, a, line, .{});
            const ev = v.object.get("ev") orelse continue;
            if (ev != .string or !std.mem.eql(u8, ev.string, "recipe_outcome")) continue;
            rec.executed = v.object.get("executed").?.bool;
            rec.verified = v.object.get("verified").?.bool;
            rec.success = v.object.get("success").?.bool;
            seen = true;
        }
        try std.testing.expect(seen);
        return rec;
    }
};

fn setup() void {
    orchestrator.g_mode = .on;
    orchestrator.handoff_active = false;
    orchestrator.g_executor_seat = false;
    orchestrator.g_phase = .none;
    orchestrator.g_handoff_plan = null;
    orchestrator.g_replan_reason = null;
    orchestrator.g_replan_exhausted = false;
    main_mod.plan_mode = false;
    orch.g_arms = &.{};
    orch_rows.clearPending();
    Script.hands_off = true;
}

test "#1994: an executor that returns only text does not credit an edit-and-verify hand-off" {
    const saved = Saved.save();
    defer saved.restore();
    setup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var h: Harness = undefined;
    h.init();
    defer h.deinit();

    var root = try testAgentFor(a, "openai", .responses, "gpt-6-astra");
    const rec = try h.turn(&root, a, .text_only);
    // The executor's words reach the user unchanged; only the record changes.
    try std.testing.expectEqualStrings(no_change, rec.text);
    try std.testing.expectEqual(@as(?f64, 0), rec.score);
    try std.testing.expect(!rec.landed);
    try std.testing.expect(!rec.executed);
    try std.testing.expect(!rec.verified);
    try std.testing.expect(!rec.success);
}

fn expectCredited(rec: Recorded) !void {
    try std.testing.expectEqual(@as(?f64, 1), rec.score);
    try std.testing.expect(rec.executed);
    try std.testing.expect(rec.verified);
    try std.testing.expect(rec.success);
}

test "#1994 control: an edit with its verification, and a verified no-op, are still credited" {
    const saved = Saved.save();
    defer saved.restore();
    setup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var h: Harness = undefined;
    h.init();
    defer h.deinit();

    var root = try testAgentFor(a, "openai", .responses, "gpt-6-astra");
    try expectCredited(try h.turn(&root, a, .edit_and_verify));
    // A plan already satisfied: the executor checked and changed nothing.
    try expectCredited(try h.turn(&root, a, .verified_noop));
    try expectCredited(try h.turn(&root, a, .replan_then_edit));
}

test "#1994 control: an explicit pause or a refused tool call is not recorded as an unexecuted hand-off" {
    const saved = Saved.save();
    defer saved.restore();
    setup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var h: Harness = undefined;
    h.init();
    defer h.deinit();

    var root = try testAgentFor(a, "openai", .responses, "gpt-6-astra");
    for ([_]Exec{ .pause, .denied }) |exec| {
        const rec = try h.turn(&root, a, exec);
        try std.testing.expectEqual(@as(?f64, 1), rec.score);
        try std.testing.expect(rec.executed);
        try std.testing.expect(!orchestrator.g_handoff_unexecuted);
    }
}

test "#1994: after a replan, the pass that returns must itself have acted" {
    const saved = Saved.save();
    defer saved.restore();
    setup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var h: Harness = undefined;
    h.init();
    defer h.deinit();

    var root = try testAgentFor(a, "openai", .responses, "gpt-6-astra");
    const rec = try h.turn(&root, a, .replan_then_text);
    try std.testing.expectEqual(@as(usize, 2), Script.exec_passes);
    try std.testing.expectEqual(@as(?f64, 0), rec.score);
    try std.testing.expect(!rec.executed);
    try std.testing.expect(!rec.verified);
}

test "#1994 control: single-seat and answered-in-planning turns are unchanged" {
    const saved = Saved.save();
    defer saved.restore();
    setup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var h: Harness = undefined;
    h.init();
    defer h.deinit();

    var root = try testAgentFor(a, "openai", .responses, "gpt-6-astra");
    try std.testing.expect(!(try h.turn(&root, a, .text_only)).executed);

    // The next turn starts clean: a plain reply on one seat is an ordinary chat turn.
    orchestrator.g_mode = .off;
    const single = try h.turn(&root, a, .text_only);
    try std.testing.expectEqualStrings(no_change, single.text);
    try std.testing.expectEqual(@as(?f64, null), single.score);
    try std.testing.expect(single.executed and single.verified and single.success);
    try std.testing.expectEqual(@as(usize, 1), Script.exec_passes);

    // A planner that answers without handing off files no hand-off outcome.
    orchestrator.g_mode = .on;
    Script.hands_off = false;
    const answered = try h.turn(&root, a, .text_only);
    try std.testing.expectEqual(@as(?f64, null), answered.score);
    try std.testing.expect(answered.executed and answered.verified and answered.success);
    try std.testing.expectEqual(@as(usize, 0), Script.exec_passes);
}
