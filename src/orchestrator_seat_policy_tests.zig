//! #1906: the compaction policy of an orchestrator hand-off's executor seat,
//! the executor headroom guard, the replan path's seat crossings, and the
//! seat-change expansion that manual switches still need.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const main_mod = @import("main.zig");
const Agent = @import("agent.zig").Agent;
const Keys = @import("provider.zig").Keys;
const provider_mod = @import("provider.zig");
const orchestrator = @import("orchestrator_mode.zig");
const orchestrator_turn = @import("orchestrator_turn.zig");
const orch = @import("orchestration_policy.zig");
const orch_rows = @import("orchestration_rows.zig");
const named_work = @import("named_work.zig");
const server_compact = @import("agent_server_compact.zig");
const compaction_window = @import("compaction_window.zig");
const checkpoint = @import("compaction_checkpoint.zig");
const testAgentFor = @import("agent_request_body_responses.zig").testAgentFor;

const task = "Refactor src/foo.zig and src/bar.zig to add timeout support and run zig build test";

test { // main.zig's test root is at its line cap; carry the hand-off evidence tests in from here
    _ = @import("orchestrator_handoff_evidence_tests.zig");
    _ = @import("orchestrator_seat_portable_tests.zig");
}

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
    pct: ?u8,
    server: ?bool,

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
            .pct = provider_mod.g_compact_pct_override,
            .server = server_compact.g_server_compact_override,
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
        provider_mod.g_compact_pct_override = self.pct;
        server_compact.g_server_compact_override = self.server;
        orch_rows.clearPending();
    }
};

fn reset() void {
    orchestrator.handoff_active = false;
    orchestrator.g_executor_seat = false;
    orchestrator.g_phase = .none;
    orchestrator.g_handoff_plan = null;
    orchestrator.g_replan_reason = null;
    orchestrator.g_replan_exhausted = false;
    main_mod.plan_mode = false;
    orch.g_arms = &.{};
    server_compact.g_server_compact_override = true;
}

/// Pad history with one completed exchange of about `tokens` tokens.
fn padHistory(root: *Agent, a: Allocator, tokens: usize) !void {
    const text = try a.alloc(u8, tokens * 4);
    for (text, 0..) |*c, i| c.* = if (i % 50 == 49) ' ' else 'a' + @as(u8, @intCast(i % 26));
    try root.messages.append(try named_work.responsesUserMessage(a, text));
    try root.messages.append(try @import("messages.zig").textMessage(a, "assistant", "done"));
}

const Script = struct {
    var calls: usize = 0;
    var models: [8][]const u8 = @splat("");
    var plan_flags: [8]bool = @splat(false);
    var seat_flags: [8]bool = @splat(false);
    var replans: bool = false;

    fn reset(with_replans: bool) void {
        calls = 0;
        models = @splat("");
        plan_flags = @splat(false);
        seat_flags = @splat(false);
        replans = with_replans;
    }

    fn runPhase(root: *Agent, _: *Keys, _: Allocator, _: ?*Io.Writer) anyerror![]const u8 {
        const idx = calls;
        calls += 1;
        models[idx] = root.provider.model;
        plan_flags[idx] = main_mod.plan_mode;
        seat_flags[idx] = orchestrator.g_executor_seat;
        if (main_mod.plan_mode) {
            orchestrator.g_handoff_plan = "edit src/foo.zig and src/bar.zig";
            return "planned";
        }
        if (replans and !orchestrator.g_replan_exhausted) {
            orchestrator.g_replan_reason = "missing detail";
            return "escalated";
        }
        return "executed";
    }
};

test "#1906: the executor seat of a hand-off compacts in plain text; every other seat keeps the server arm" {
    const saved = Saved.save();
    defer saved.restore();
    reset();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var root = try testAgentFor(a, "openai", .responses, "gpt-6-sol");
    var child = try testAgentFor(a, "openai", .responses, "gpt-6-sol");
    child.sub = true;
    root.last_context_tokens = root.provider.compactAt();
    root.context_local_tokens = root.last_context_tokens;

    try std.testing.expect(server_compact.armFor(&root));
    try std.testing.expect(server_compact.serverOnlyFor(&root));
    try std.testing.expect(server_compact.directive(&root) != null);

    orchestrator.g_executor_seat = true;
    try std.testing.expect(server_compact.leavingSeat(&root));
    try std.testing.expect(!server_compact.armFor(&root));
    try std.testing.expect(!server_compact.serverOnlyFor(&root));
    try std.testing.expect(server_compact.directive(&root) == null);
    // The provider's own capability is unchanged; only this seat's use of it.
    try std.testing.expect(server_compact.enabled(root.provider));
    // A child keeps its own history, which never crosses back to the planner.
    try std.testing.expect(server_compact.armFor(&child));
    try std.testing.expect(server_compact.serverOnlyFor(&child));
}

test "#1906: Auto declines a hand-off the executor has no room for, and On executes on the planner" {
    const saved = Saved.save();
    defer saved.restore();
    reset();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var keys: Keys = .{ .values = @splat(null) };
    provider_mod.g_compact_pct_override = 5;

    var root = try testAgentFor(a, "openai", .responses, "gpt-6-astra");
    root.provider.context = 4_000_000; // the planner's line is far away
    const planner = root.provider.model;
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    try std.testing.expect(orchestrator.executorHasRoom(&root, exec));
    try padHistory(&root, a, exec.compactAt());
    try root.messages.append(try named_work.responsesUserMessage(a, task));
    try std.testing.expect(!orchestrator.executorHasRoom(&root, exec));
    try std.testing.expect(orchestrator.shouldPlanAuto(&root, task)); // only the room decides

    orchestrator.g_mode = .auto;
    Script.reset(false);
    try std.testing.expectEqualStrings("executed", try orchestrator_turn.run(&root, &keys, a, null, &Script.runPhase));
    try std.testing.expectEqual(@as(usize, 1), Script.calls);
    try std.testing.expect(!Script.plan_flags[0]);
    try std.testing.expectEqualStrings(planner, Script.models[0]);

    orchestrator.g_mode = .on;
    Script.reset(false);
    try std.testing.expectEqualStrings("executed", try orchestrator_turn.run(&root, &keys, a, null, &Script.runPhase));
    try std.testing.expectEqual(@as(usize, 2), Script.calls);
    try std.testing.expectEqualStrings(planner, Script.models[1]);
    try std.testing.expect(!Script.seat_flags[1]); // the planner keeps its own policy
    try std.testing.expect(!orchestrator.g_executor_seat);
}

test "#1906: replan escalations and the final pass run on the planner's compaction policy" {
    const saved = Saved.save();
    defer saved.restore();
    reset();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var keys: Keys = .{ .values = @splat(null) };

    var root = try testAgentFor(a, "openai", .responses, "gpt-6-astra");
    const planner = root.provider.model;
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    try root.messages.append(try named_work.responsesUserMessage(a, task));
    orchestrator.g_mode = .on;
    Script.reset(true);
    try std.testing.expectEqualStrings("executed", try orchestrator_turn.run(&root, &keys, a, null, &Script.runPhase));
    // plan, exec, replan, exec, replan, exec, final pass on the planner.
    try std.testing.expectEqual(@as(usize, 7), Script.calls);
    for (0..7) |i| {
        const on_exec = !Script.plan_flags[i] and i != 6;
        try std.testing.expectEqualStrings(if (on_exec) exec.model else planner, Script.models[i]);
        try std.testing.expectEqual(on_exec, Script.seat_flags[i]);
    }
    try std.testing.expect(!orchestrator.g_executor_seat);
    try std.testing.expectEqualStrings(planner, root.provider.model);
}

test "#1906: a manual seat change still expands a foreign blob instead of replaying it" {
    const saved = Saved.save();
    defer saved.restore();
    reset();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var raw: [12]u8 = undefined;
    try std.testing.io.randomSecure(&raw);
    const session = try std.fmt.allocPrint(a, "seat-policy--{s}", .{std.fmt.bytesToHex(raw, .lower)});
    defer {
        const path = std.fmt.allocPrint(a, ".graff/sessions/{s}", .{session}) catch unreachable;
        Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
    }

    // An executor blob that predates this fix, e.g. in a resumed session.
    var root = try testAgentFor(a, "openai", .responses, "gpt-6-sol");
    root.session_name = session;
    root.tracer = null;
    const before = root.messages.items[0];
    const blob = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"compaction\",\"encrypted_content\":\"minted-for-the-executor\"}", .{});
    try checkpoint.preserve(&root, &.{before}, &.{blob});
    root.messages.clearRetainingCapacity();
    try root.messages.append(blob);
    try root.messages.append(try named_work.responsesUserMessage(a, "later"));

    // The same switch core /model uses, without persisting the selection.
    const note = try @import("providers.zig").applyProviderInner(&root, a, root.provider.withModel("gpt-6-astra"), false);
    try std.testing.expect(std.mem.indexOf(u8, note, "opaque state expanded from checkpoint") != null);
    try std.testing.expect(compaction_window.latestBlob(root.messages.items) == null);
    try std.testing.expectEqual(@as(usize, 2), root.messages.items.len);
}

test "seats share compaction state only on one provider, wire, URL and credential" {
    const base: provider_mod.Provider = .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "https://example.test/v1/responses", .api_key = "tok-a", .model = "planner-model", .context = 400_000, .account = "acct-1", .source = .login };
    var exec = base;
    exec.model = "executor-model";
    try std.testing.expect(orchestrator.sharesCompactionState(base, exec));
    // A login token that refreshed mid-turn is the same account.
    exec.api_key = "tok-b";
    try std.testing.expect(orchestrator.sharesCompactionState(base, exec));
    // Another account on the same provider is not.
    var other = exec;
    other.account = "acct-2";
    try std.testing.expect(!orchestrator.sharesCompactionState(base, other));
    // Nor is a plan handing over to a parked metered key (#471).
    other = exec;
    other.source = .stored;
    try std.testing.expect(!orchestrator.sharesCompactionState(base, other));
    // Two stored keys of one provider, no account id: the key is the identity.
    var keyed = base;
    keyed.account = "";
    keyed.source = .stored;
    var keyed_exec = keyed;
    keyed_exec.model = "executor-model";
    try std.testing.expect(orchestrator.sharesCompactionState(keyed, keyed_exec));
    keyed_exec.api_key = "sk-other";
    try std.testing.expect(!orchestrator.sharesCompactionState(keyed, keyed_exec));
    // Provider, wire and URL as before.
    other = exec;
    other.id = "chatgpt-new";
    try std.testing.expect(!orchestrator.sharesCompactionState(base, other));
    other = exec;
    other.url = "https://elsewhere.test/v1/responses";
    try std.testing.expect(!orchestrator.sharesCompactionState(base, other));
}
