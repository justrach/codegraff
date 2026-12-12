//! Same-conversation Phase 1 (Plan) -> Phase 2 (Execute) turn driver.
//!
//! Coordinates read-only planning on the user's root model, in-place seat
//! switching to the resolved cheaper executor model, bounded [plan review]
//! escalations back to the planner, and guaranteed state restoration.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const main_mod = @import("main.zig");
const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const Provider = @import("provider.zig").Provider;
const providers = @import("providers.zig");
const Keys = @import("provider.zig").Keys;
const orchestrator = @import("orchestrator_mode.zig");
const messages = @import("messages.zig");
const named_work = @import("named_work.zig");
const session_wake = @import("session_wake.zig");
const engine_sink = @import("engine_sink.zig");
const orch = @import("orchestration_policy.zig");
const orch_rows = @import("orchestration_rows.zig");
const trace = @import("trace.zig");

pub const max_replans: u8 = 2;

pub const SinglePhaseFn = *const fn (root: *Agent, keys: *Keys, arena: Allocator, out: ?*Io.Writer) anyerror![]const u8;

fn appendHarnessNotice(root: *Agent, text: []const u8) !void {
    const alloc = root.historyAlloc();
    var msg = try named_work.userNudge(alloc, root.provider.kind, text);
    try msg.object.put(alloc, session_wake.origin_key, .{ .string = "notification" });
    try root.messages.append(msg);
}

fn emitStatus(root: *Agent, out: ?*Io.Writer, text: []const u8) void {
    engine_sink.forSession(root, out).emit(root.io, .{ .session_notice = .{ .text = text, .tone = .dim } });
}

fn switchSeatInPlace(root: *Agent, arena: Allocator, target: Provider, saved_fallback_active: bool) !void {
    root.closeCodexWs();
    _ = try providers.applyProviderInner(root, arena, target, false);
    root.fallback_active = saved_fallback_active;
}

fn noticeText(item: std.json.Value) ?[]const u8 {
    if (!session_wake.isNotice(item) or item != .object) return null;
    const content = item.object.get("content") orelse return null;
    return switch (content) {
        .string => |s| s,
        .array => |arr| blk: {
            for (arr.items) |blk_val| {
                if (blk_val != .object) continue;
                const tx = blk_val.object.get("text") orelse continue;
                if (tx == .string) break :blk tx.string;
            }
            break :blk null;
        },
        else => null,
    };
}

/// Phase directives, plan reviews and retirement markers alike.
pub fn isOrchestratorNotice(item: std.json.Value) bool {
    const text = noticeText(item) orelse return false;
    return std.mem.startsWith(u8, text, "[orchestrator mode ") or
        std.mem.startsWith(u8, text, "[orchestrator history ") or
        std.mem.startsWith(u8, text, "[plan review]");
}

/// Appended after directives that no longer apply. Starts with
/// "[orchestrator history " so isOrchestratorNotice skips it like any
/// orchestrator notice.
pub const retired_marker =
    \\[orchestrator history — retired]
    \\The orchestrator directives above belonged to an earlier turn and no longer apply: planning mode and the plan handoff tools are off. Handle the latest user request directly with the current tools.
;

fn isLiveDirective(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "[orchestrator mode ") or std.mem.startsWith(u8, text, "[plan review]");
}

/// Retire obsolete orchestrator phase directives outside an active baton so
/// later single-phase turns or forked children never treat Phase 1 read-only
/// rules or `exit_plan_mode`/`enter_plan_mode` prompts as live (#1908).
///
/// ADR 0371: by appending one marker after them, never by rewriting or
/// removing them. Every wire has already sent those messages: an in-place
/// edit made claude-agent restart its process, broke the Responses chain's
/// delta and every prompt cache from the directive on, once per turn.
/// Idempotent: nothing is appended when the newest orchestrator notice is
/// already history.
///
/// It runs when the next turn starts (run) or before the next request
/// (retireBeforeRequest), never when a turn ends: the marker then follows the
/// new prompt instead of sitting between the last turn's tool result and it,
/// and between turns history still ends on the turn's own answer.
pub fn retireDirectives(root: *Agent) void {
    const min_idx: usize = if (@import("compaction_window.zig").latestBlob(root.messages.items)) |b| b + 1 else 0;
    var i = root.messages.items.len;
    while (i > min_idx) {
        i -= 1;
        const text = noticeText(root.messages.items[i]) orelse continue;
        if (isLiveDirective(text)) break;
        if (std.mem.startsWith(u8, text, "[orchestrator history ")) return;
    } else return;
    appendHarnessNotice(root, retired_marker) catch {};
}

/// Before every request: retire outside a baton, and always in a child, which
/// may have forked the parent's live directive. Never inside a compaction
/// side call (note to self, summary, mix extract): its last message is its own
/// instruction, and a marker after that would tell it to go do the user's task.
pub fn retireBeforeRequest(self: *Agent) void {
    if (self.compaction_request) return;
    if (self.sub or !orchestrator.handoff_active) retireDirectives(self);
}

fn restorePlannerSeat(
    root: *Agent,
    arena: Allocator,
    saved_planner: Provider,
    saved_fallback_active: bool,
    allow_live_compact: bool,
) void {
    orchestrator.g_executor_seat = false; // compaction policy is the planner's again
    orchestrator.g_planner_seat = null;
    const same_seat = std.mem.eql(u8, root.provider.id, saved_planner.id) and
        std.mem.eql(u8, root.provider.model, saved_planner.model);
    if (same_seat) return;
    const had_blob = @import("compaction_window.zig").latestBlob(root.messages.items) != null;
    const keep_state = orchestrator.sharesCompactionState(root.provider, saved_planner);
    root.closeCodexWs();
    _ = providers.applySeat(root, arena, saved_planner, !keep_state) catch {};
    root.fallback_active = saved_fallback_active;
    if (had_blob and @import("compaction_window.zig").latestBlob(root.messages.items) == null) {
        const threshold = root.provider.compactAt();
        if (threshold > 0 and root.effectiveContextTokens() >= threshold) {
            _ = @import("compact_prune.zig").pruneOldToolResults(root, 6, 4096);
            root.rebaseContextMeter();
            if (allow_live_compact and root.effectiveContextTokens() >= threshold and
                !Agent.esc_cancel.load(.acquire) and !@import("acp_engine.zig").cancel_flag.load(.acquire))
            {
                root.compactOrRecover(root.provider.nearContextLimit(root.effectiveContextTokens()));
                root.rebaseContextMeter();
            }
        }
    }
}

fn isWakeOrSteerOrigin(item: std.json.Value) bool {
    if (item != .object) return false;
    const v = item.object.get(session_wake.origin_key) orelse return false;
    return v == .string and (std.mem.eql(u8, v.string, "notification") or
        std.mem.eql(u8, v.string, session_wake.steer_origin));
}

fn activeAutonomousGoal(root: *const Agent) bool {
    const g = root.goal orelse return false;
    return g.status == .active and !g.standing;
}

fn isAutonomousOrNoticeTurn(items: []const std.json.Value, raw_user_text: []const u8) bool {
    if (std.mem.indexOf(u8, raw_user_text, "[harness note: this is an autonomous run.") != null or
        std.mem.indexOf(u8, raw_user_text, "[pace:") != null) return true;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        // Skip orchestrator's own internal phase/review directives left in history.
        if (isOrchestratorNotice(items[i])) continue;
        if (isWakeOrSteerOrigin(items[i])) return true;
        if (messages.userPromptText(items[i]) != null) return false;
    }
    return false;
}

pub fn run(root: *Agent, keys: *Keys, arena: Allocator, out: ?*Io.Writer, singlePhase: SinglePhaseFn) anyerror![]const u8 {
    if (!root.sub) orchestrator.g_handoff_unexecuted = false;
    if (root.fallback_blocked) return singlePhase(root, keys, arena, out);
    if (!root.sub and !orchestrator.handoff_active) {
        retireDirectives(root);
        @import("agent_compact_recover.zig").turnStarted(root); // once per user turn, not per phase
    }
    if (root.sub or main_mod.plan_mode or root.text_only or
        root.output_schema != null or root.review_mode or orchestrator.g_mode == .off or
        activeAutonomousGoal(root) or @import("unharnessed_mode.zig").enabled())
    {
        return singlePhase(root, keys, arena, out);
    }

    const exec_provider = orchestrator.resolveExecutor(root.provider, root.reasoning) orelse {
        return singlePhase(root, keys, arena, out);
    };
    const raw_user_text = messages.latestUserText(root.messages.items);
    // A swarm turn stays on the root seat: the root fans out and integrates (ADR 0380).
    if (isAutonomousOrNoticeTurn(root.messages.items, raw_user_text) or @import("swarm_cmd.zig").isTurnText(raw_user_text)) {
        return singlePhase(root, keys, arena, out);
    }
    const user_text = std.mem.trim(u8, orchestrator.stripHarnessNotes(raw_user_text), " \t\r\n");
    // An executor already at its compaction line would compact on arrival (#1906).
    if (orchestrator.g_mode == .auto and
        (orchestrator.autoKeepsSeat() or !orchestrator.shouldPlanAuto(root, user_text) or !orchestrator.executorHasRoom(root, exec_provider)))
    {
        return singlePhase(root, keys, arena, out);
    }

    const saved_planner = root.provider;
    const saved_plan_mode = main_mod.plan_mode;
    const saved_fallback_active = root.fallback_active;
    const saved_subagent_provider = root.subagent_provider;
    const task_key = orchestrator.resolveTaskKey(root, user_text);
    const remaining = if (root.run_budget) |b| b.remaining() else std.math.maxInt(u64);
    const calls_start = if (root.run_budget) |b| b.used() else 0;
    const decided_source: orch.Source = if (orchestrator.g_mode == .on) .explicit else .bootstrap;
    orch_rows.emitDecision(.{
        .key = task_key,
        .arm = .baton,
        .source = decided_source,
        .remaining = remaining,
    });
    orch_rows.setPending(task_key, .baton, decided_source, calls_start);

    var outcome_flushed = false;
    errdefer if (!outcome_flushed) orch_rows.clearPending();

    defer {
        orchestrator.g_phase = .none;
        orchestrator.handoff_active = false;
        orchestrator.g_handoff_plan = null;
        orchestrator.g_replan_reason = null;
        orchestrator.g_replan_exhausted = false;
        main_mod.plan_mode = saved_plan_mode;
        restorePlannerSeat(root, arena, saved_planner, saved_fallback_active, false);
        root.fallback_active = saved_fallback_active;
        root.subagent_provider = saved_subagent_provider;
        root.invalidateRootTools();
    }

    // Phase 1: read-only planning on the root frontier seat.
    orchestrator.handoff_active = true;
    orchestrator.g_phase = .planning;
    orchestrator.g_handoff_plan = null;
    orchestrator.g_replan_reason = null;
    orchestrator.g_replan_exhausted = false;
    main_mod.plan_mode = true;
    root.invalidateRootTools();

    const p1_banner = try std.fmt.allocPrint(
        arena,
        "[orchestrator] phase 1: planning on {s} (executor: {s})",
        .{ saved_planner.model, exec_provider.model },
    );
    emitStatus(root, out, p1_banner);
    if (root.tracer) |tr| tr.note("orchestrator_phase", p1_banner);

    try appendHarnessNotice(root,
        \\[orchestrator mode — phase 1: plan]
        \\Investigate read-only first using read/search/check tools.
        \\- If code changes or mutating commands are needed, call `exit_plan_mode(plan)` alone with concrete file paths, exact edits, and verification steps.
        \\- If this is purely a question requiring no edits or mutating commands, answer directly without calling `exit_plan_mode`.
    );

    const phase1_text = try singlePhase(root, keys, arena, out);
    var current_plan = orchestrator.g_handoff_plan orelse {
        orch_rows.clearPending();
        outcome_flushed = true;
        return phase1_text;
    };

    var replans_used: u8 = 0;
    while (true) {
        // Phase 2: hand execution baton to cheaper seat in-place, unless
        // history already carries opaque server compaction state, or is
        // already at the executor's compaction line (#1906).
        orchestrator.g_phase = .executing;
        orchestrator.g_replan_reason = null;
        main_mod.plan_mode = false;
        const preserve_compacted = @import("compaction_window.zig").latestBlob(root.messages.items) != null;
        const no_room = !preserve_compacted and !orchestrator.executorHasRoom(root, exec_provider);
        const active_exec = if (preserve_compacted or no_room) saved_planner else exec_provider;
        if (!std.mem.eql(u8, root.provider.id, active_exec.id) or
            !std.mem.eql(u8, root.provider.model, active_exec.model))
        {
            try switchSeatInPlace(root, arena, active_exec, saved_fallback_active);
        } else {
            root.invalidateRootTools();
        }
        // Whether this pass keeps the server arm is judged per request against
        // the provider it actually runs on (orchestrator.executorLeavesState).
        orchestrator.g_executor_seat = !preserve_compacted and !no_room;
        orchestrator.g_planner_seat = saved_planner;

        const p2_banner = if (preserve_compacted)
            try std.fmt.allocPrint(arena, "[orchestrator] phase 2: executing on {s} to preserve compacted context", .{active_exec.model})
        else if (no_room)
            try std.fmt.allocPrint(arena, "[orchestrator] phase 2: executing on {s}; context is at {s}'s compaction line", .{ active_exec.model, exec_provider.model })
        else
            try std.fmt.allocPrint(arena, "[orchestrator] handing off plan -> {s}", .{active_exec.model});
        emitStatus(root, out, p2_banner);
        if (root.tracer) |tr| tr.note("orchestrator_handoff", p2_banner);

        const exec_note = try std.fmt.allocPrint(
            arena,
            \\[orchestrator mode — phase 2: execute]
            \\Phase 1 planning is complete and read-only mode is now OFF. Carry out the approved plan below verbatim, make the edits, and verify with the relevant tests/commands.
            \\Use this session's workspace-native tools (`edit_file`, `write_file`, `shell`) or a scoped shared-cwd `subagent` for local workspace edits rather than delegating through an external MCP task service (`mcp__codegraff__run_task`).
            \\If a step fails repeatedly or hits an unresolvable missing assumption, call `enter_plan_mode(reason)` alone to escalate back for replanning.
            \\
            \\Approved plan:
            \\{s}
        ,
            .{current_plan},
        );
        try appendHarnessNotice(root, exec_note);

        const calls_before_exec = root.tool_calls_this_turn;
        const phase2_text = try singlePhase(root, keys, arena, out);
        const blocker = orchestrator.g_replan_reason orelse {
            // A normal return is not execution (#1994): the pass must have
            // called a tool (an edit, a check, even one refused permission)
            // or paused with yield_turn. An eval, when set, judges instead.
            const acted = root.tool_calls_this_turn > calls_before_exec or root.yielded != null;
            if (root.eval_cmd == null) {
                orchestrator.g_handoff_unexecuted = !acted;
                if (!acted) {
                    emitStatus(root, out, "[orchestrator] executor returned without a tool call; hand-off recorded as not executed");
                    if (root.tracer) |tr| tr.note("orchestrator_unexecuted", active_exec.model);
                }
                orch_rows.flushPending(if (acted) 1.0 else 0, if (root.run_budget) |b| b.used() else 0, 0, false, "");
            } else {
                orch_rows.clearPending();
            }
            outcome_flushed = true;
            orchestrator.g_phase = .none;
            orchestrator.handoff_active = false;
            orchestrator.g_replan_exhausted = false;
            main_mod.plan_mode = saved_plan_mode;
            root.invalidateRootTools();
            restorePlannerSeat(root, arena, saved_planner, saved_fallback_active, singlePhase == &providers.runSinglePhaseWithFallback);
            return phase2_text;
        };

        if (replans_used >= max_replans) {
            orchestrator.g_phase = .executing;
            orchestrator.g_replan_exhausted = true;
            main_mod.plan_mode = false;
            restorePlannerSeat(root, arena, saved_planner, saved_fallback_active, singlePhase == &providers.runSinglePhaseWithFallback);
            emitStatus(root, out, "[orchestrator] replan cap reached; finishing on planner seat");
            const cap_note = try std.fmt.allocPrint(
                arena,
                \\[orchestrator mode — final pass]
                \\Replan limit ({d}) reached after escalation:
                \\{s}
                \\Finish or report exact blockers directly.
            ,
                .{ max_replans, blocker },
            );
            try appendHarnessNotice(root, cap_note);
            const final_text = try singlePhase(root, keys, arena, out);
            if (root.eval_cmd == null) {
                orch_rows.flushPending(1.0, if (root.run_budget) |b| b.used() else 0, 0, false, "");
            } else {
                orch_rows.clearPending();
            }
            outcome_flushed = true;
            orchestrator.g_phase = .none;
            orchestrator.handoff_active = false;
            orchestrator.g_replan_exhausted = false;
            main_mod.plan_mode = saved_plan_mode;
            root.invalidateRootTools();
            return final_text;
        }

        replans_used += 1;
        orchestrator.g_phase = .planning;
        orchestrator.g_handoff_plan = null;
        main_mod.plan_mode = true;
        restorePlannerSeat(root, arena, saved_planner, saved_fallback_active, singlePhase == &providers.runSinglePhaseWithFallback);

        const esc_banner = try std.fmt.allocPrint(
            arena,
            "[orchestrator] escalating to {s} for plan review ({d}/{d})",
            .{ saved_planner.model, replans_used, max_replans },
        );
        emitStatus(root, out, esc_banner);
        if (root.tracer) |tr| tr.note("orchestrator_replan", esc_banner);

        const review_note = try std.fmt.allocPrint(
            arena,
            \\[plan review]
            \\Execution escalated back with blocker:
            \\{s}
            \\Inspect the current workspace state read-only and call `exit_plan_mode(plan)` with a revised plan to resume execution, or answer directly if blocked on user input.
        ,
            .{blocker},
        );
        try appendHarnessNotice(root, review_note);

        const replan_text = try singlePhase(root, keys, arena, out);
        current_plan = orchestrator.g_handoff_plan orelse {
            orch_rows.clearPending();
            outcome_flushed = true;
            return replan_text;
        };
    }
}
