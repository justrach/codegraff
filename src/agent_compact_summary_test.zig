//! #379: escalation evidence for complete-but-unusable compaction summaries.
//! Sibling of agent_compact_test.zig (which is at the 600-line ceiling).

const std = @import("std");
const Agent = @import("agent.zig").Agent;
const compact = @import("agent_compact.zig");
const repeatedEmptySummaryFailure = compact.repeatedEmptySummaryFailure;
const handoff_note = @import("compact_handoff_note.zig");
const session_transcript = @import("session_transcript.zig");
const compact_instruction = @import("prompts.zig").compact_instruction;

test "repeated empty summaries unlock bounded recovery (#379)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var agent: Agent = undefined;
    agent.provider = .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-5", .context = 100_000 };
    agent.messages = std.json.Array.init(a);
    agent.sub = false;
    agent.strict = false;
    agent.sys_normal = "";
    agent.sys_strict = "";
    agent.tools_responses = "";
    agent.last_context_tokens = 85_000; // over compact@ (80%), well under 95%
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.compact_summary_failures = 0;

    // One empty summary is not evidence; two consecutive are.
    try std.testing.expect(!repeatedEmptySummaryFailure(&agent, error.EmptySummary));
    try std.testing.expectEqual(@as(u8, 1), agent.compact_summary_failures);
    try std.testing.expect(repeatedEmptySummaryFailure(&agent, error.EmptySummary));

    // Truncated summaries count toward the same streak.
    agent.compact_summary_failures = 1;
    try std.testing.expect(repeatedEmptySummaryFailure(&agent, error.IncompleteSummary));

    // Any other failure kind breaks the streak — transport noise is not proof
    // the model can't summarize.
    agent.compact_summary_failures = 1;
    try std.testing.expect(!repeatedEmptySummaryFailure(&agent, error.ApiError));
    try std.testing.expectEqual(@as(u8, 0), agent.compact_summary_failures);

    // Under the compaction threshold there is nothing to escape from.
    agent.last_context_tokens = 10_000;
    agent.context_local_tokens = 0;
    agent.compact_summary_failures = 1;
    try std.testing.expect(!repeatedEmptySummaryFailure(&agent, error.EmptySummary));

    // Unknown context windows never authorize destructive recovery.
    agent.provider.context = 0;
    agent.last_context_tokens = 85_000;
    agent.compact_summary_failures = 1;
    try std.testing.expect(!repeatedEmptySummaryFailure(&agent, error.EmptySummary));
}

// #411 appended a "what persists" note to the summary REQUEST. #379 classifies
// the RESPONSE to that request, so the two must not interact: the request still
// LEADS with the byte-identical instruction, carries none of the after-the-fact
// ground truth, and two consecutive unusable replies still escalate exactly as
// they did. A note that changed the request's head is the shape of regression
// this guards - it would be invisible in #411's own tests.
test "#411's request note leaves #379's empty-summary escalation exactly as it was" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    session_transcript.resetForTest();
    defer session_transcript.resetForTest();

    var agent: Agent = undefined;
    agent.provider = .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-5", .context = 100_000 };
    agent.messages = std.json.Array.init(a);
    agent.sub = false;
    agent.review_mode = false;
    agent.snapshots = null;
    agent.session_name = "";
    agent.strict = false;
    agent.sys_normal = "";
    agent.sys_strict = "";
    agent.tools_responses = "";
    agent.last_context_tokens = 85_000;
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.compact_summary_failures = 0;

    const request = try handoff_note.summaryRequest(a, &agent);
    try std.testing.expect(std.mem.startsWith(u8, request, compact_instruction));
    try std.testing.expect(!handoff_note.usableSummary(request));
    try std.testing.expect(!handoff_note.usableSummary(" **None.** "));
    try std.testing.expect(handoff_note.usableSummary("User requested staging only. Tests pending."));
    try std.testing.expect(std.mem.indexOf(u8, request, "durable state, re-derived") == null);
    try std.testing.expect(!repeatedEmptySummaryFailure(&agent, error.EmptySummary));
    try std.testing.expect(repeatedEmptySummaryFailure(&agent, error.EmptySummary));
    // And a usable summary still ends the streak, which is what stops a healthy
    // session accumulating its way into an emergency trim.
    agent.compact_summary_failures = 0;
    try std.testing.expect(!repeatedEmptySummaryFailure(&agent, error.ApiError));
}

const support = @import("agent_compact_test_support.zig");
const messages = @import("messages.zig");
const wake = @import("session_wake.zig");

test "client handoff keeps recent requests and steering corrections as ordered history, not new instructions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = support.subAgent(a, false);
    const history = [_]std.json.Value{
        try messages.textMessage(a, "user", "older request"),
        try @import("named_work.zig").responsesUserMessage(a, "Deploy the patch."),
        try @import("interactions_steps.zig").userInput(a, "Actually, staging only."),
        try wake.steerMessage(a, "Stop.\nDo not deploy."),
        try messages.textMessage(a, "assistant", "excluded proposal"),
        try messages.textMessage(a, "tool", "excluded result"),
        try messages.textMessage(a, "system", "excluded system"),
        try messages.textMessage(a, "user", "[peer] excluded wake"),
        try wake.message(a, "excluded notice"),
        try messages.userNote(a, .interactions, "excluded older handoff"),
        try support.toolResultMsg(a, "excluded tool_result"),
        try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"role":"user","content":[{"type":"text","text":"excluded mixed block"},{"type":"tool_result","content":"excluded"}]}
        , .{}),
        try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"type":"reasoning","encrypted_content":"excluded opaque state","summary":[{"text":"excluded"}]}
        , .{}),
    };
    const text = try handoff_note.clientHandoff(a, &root, "A deployment was planned.", "Goal paused.", &history);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"Deploy the patch.\"\n\"Actually, staging only.\"\n\"Stop.\\nDo not deploy.\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "older request") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "excluded") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, @import("prompt_text.zig").constraint_authority_note ++ "\n\nGoal paused.") != null);
    var prep: handoff_note.Preparation = .{ .scratch = .init(std.testing.allocator) };
    defer prep.deinit(root.io);
    prep.start(&root, &history);
    const pins = try prep.finish(&root, &history);
    try std.testing.expectEqualStrings(text, try handoff_note.preparedHandoff(a, &root, "A deployment was planned.", "Goal paused.", &history, pins));
    const installed = try messages.userNote(a, .anthropic, text);
    try std.testing.expect(messages.userPromptText(installed) == null);
    const next = try handoff_note.clientHandoff(a, &root, "Next summary.", null, &.{installed});
    try std.testing.expect(std.mem.indexOf(u8, next, "Do not deploy.") == null);
}

test "client handoff never cuts a correction in half, quotes stale requests past it or changes a child mandate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = support.subAgent(a, false);
    const long: [800]u8 = @splat('"'); // the escaped quote, not just the source, must fit
    const history = [_]std.json.Value{
        try messages.textMessage(a, "user", "stale request"),
        try messages.textMessage(a, "user", &long),
        try messages.textMessage(a, "user", "只需测试。"),
    };
    const text = try handoff_note.clientHandoff(a, &root, "Earlier work.", null, &history);
    try std.testing.expect(std.mem.indexOf(u8, text, "只需测试。") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "stale request") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\\\"") == null);
    root.sub = true;
    const plain = try handoff_note.handoff(a, &root, "Earlier work.", null, &history);
    try std.testing.expectEqualStrings(plain, try handoff_note.clientHandoff(a, &root, "Earlier work.", null, &history));
    root.sub = false;
    root.review_mode = true;
    try std.testing.expectEqualStrings(plain, try handoff_note.clientHandoff(a, &root, "Earlier work.", null, &history));
}
