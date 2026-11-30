//! ADR 0371: an orchestrator turn never rewrites history a wire already
//! sent, and an in-place edit is never a compaction to its readers.

const std = @import("std");
const Agent = @import("agent.zig").Agent;
const history_gen = @import("history_gen.zig");
const backoff = @import("compact_backoff.zig");
const orchestrator_turn = @import("orchestrator_turn.zig");
const claude_agent = @import("claude_agent.zig");
const ca_history = @import("claude_agent_history.zig");
const session = @import("claude_agent_session.zig");
const named_work = @import("named_work.zig");
const testAgentFor = @import("agent_request_body_responses.zig").testAgentFor;

const phase1 = "[orchestrator mode — phase 1: plan]\nInvestigate read-only first. Call exit_plan_mode before editing.";

/// A claude-agent root whose first turn ran Phase 1 and was answered.
fn plannedTurn(arena: std.mem.Allocator) !Agent {
    var root = try testAgentFor(arena, "claude-agent", .anthropic, "claude-sonnet-5-5");
    var notice = try named_work.userNudge(arena, root.provider.kind, phase1);
    try notice.object.put(arena, @import("session_wake.zig").origin_key, .{ .string = "notification" });
    try root.messages.append(notice);
    var reply: std.json.ObjectMap = .empty;
    try reply.put(arena, "role", .{ .string = "assistant" });
    try reply.put(arena, "content", .{ .string = "answered directly" });
    try root.messages.append(.{ .object = reply });
    return root;
}

fn heldAt(a: std.mem.Allocator, root: *const Agent, now: i64) session.Session {
    var s: session.Session = undefined;
    s.props_fp = 1;
    s.rewrites = root.history_rewrites;
    s.seen = root.messages.items.len;
    s.seen_fp = ca_history.hashMessages(a, root.messages.items);
    s.used_ms = now;
    s.awaiting = false;
    s.pending = .empty;
    return s;
}

test "retiring orchestrator directives leaves sent history byte-identical and bumps no generation (ADR 0371)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root = try plannedTurn(a);
    const sent = root.messages.items.len;
    const sent_fp = ca_history.hashMessages(a, root.messages.items);

    orchestrator_turn.retireDirectives(&root);
    try std.testing.expectEqual(@as(u32, 0), root.history_rewrites);
    try std.testing.expectEqual(@as(u32, 0), history_gen.generation(&root));
    try std.testing.expectEqual(sent + 1, root.messages.items.len);
    try std.testing.expectEqual(sent_fp, ca_history.hashMessages(a, root.messages.items[0..sent]));
    // Idempotent: the next request's retire finds the marker and adds nothing.
    orchestrator_turn.retireDirectives(&root);
    try std.testing.expectEqual(sent + 1, root.messages.items.len);
}

test "an orchestrator turn or an in-place edit while over the line compacts, never holds (ADR 0371)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root = try plannedTurn(a);
    root.compact_backoff.steps = 10; // a long-running session with no recent compaction
    const window: u64 = 1_000_000;

    orchestrator_turn.retireDirectives(&root);
    backoff.step(&root.compact_backoff, root.history_rewrites, true);
    try std.testing.expectEqual(backoff.Gate.compact, backoff.gate(&root.compact_backoff, 78_000, window, false));

    history_gen.note(&root, .edit); // e.g. hosted tool-search items stripped
    backoff.step(&root.compact_backoff, root.history_rewrites, true);
    try std.testing.expectEqual(backoff.Gate.compact, backoff.gate(&root.compact_backoff, 79_000, window, false));

    // A real compaction that leaves the context over the line still holds (#1686).
    history_gen.note(&root, .compaction);
    backoff.step(&root.compact_backoff, root.history_rewrites, true);
    try std.testing.expectEqual(backoff.Gate.hold_started, backoff.gate(&root.compact_backoff, 77_000, window, false));
}

test "claude-agent reuses its process across an orchestrator turn; only compaction is reported as one (ADR 0371)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now: i64 = 10 * std.time.ms_per_hour;
    var root = try plannedTurn(a);
    const s = heldAt(a, &root, now);

    orchestrator_turn.retireDirectives(&root);
    try root.messages.append(try named_work.userNudge(a, root.provider.kind, "next prompt"));
    try std.testing.expectEqual(@as(?[]const u8, null), claude_agent.staleBecause(a, &s, 1, root.history_rewrites, root.messages.items, now));

    // An edit of a message the process already holds needs a fresh one, and
    // says so plainly; it is not a compaction.
    var edited = try plannedTurn(a);
    const t = heldAt(a, &edited, now);
    edited.messages.items[1] = try named_work.userNudge(a, edited.provider.kind, "[orchestrator history — rewritten]");
    history_gen.note(&edited, .edit);
    try std.testing.expectEqualStrings("restart: earlier history changed", claude_agent.staleBecause(a, &t, 1, edited.history_rewrites, edited.messages.items, now).?);

    history_gen.note(&edited, .compaction);
    try std.testing.expectEqualStrings("restart: history was compacted or trimmed", claude_agent.staleBecause(a, &t, 1, edited.history_rewrites, edited.messages.items, now).?);
}

test "a compaction side call never gets a retirement marker after its instruction (ADR 0371)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The note to self on a cache fork: the live directive kept verbatim, its
    // instruction last, built as compact_note_glue builds it.
    var root = try plannedTurn(a);
    _ = root.messages.pop(); // still inside the orchestrated turn
    var note = root;
    note.messages = try @import("compaction_input.zig").noteInput(a, root.messages.items, true);
    try note.messages.append(try @import("messages.zig").textMessage(a, "user", @import("compact_note.zig").instruction));
    note.sub = true;
    note.compaction_request = true;
    orchestrator_turn.retireBeforeRequest(&note);
    const last = note.messages.items[note.messages.items.len - 1];
    try std.testing.expect(std.mem.indexOf(u8, try std.json.Stringify.valueAlloc(a, last, .{}), "FUTURE SELF") != null);
    // An ordinary child that forked the same history does retire it.
    note.compaction_request = false;
    orchestrator_turn.retireBeforeRequest(&note);
    const marker = try std.json.Stringify.valueAlloc(a, note.messages.items[note.messages.items.len - 1], .{});
    try std.testing.expect(std.mem.indexOf(u8, marker, "retired") != null);
}
