//! Tests for Qwen4 wire, effort, cache, routing, and worker decisions (ADR 0404).

const std = @import("std");
const Value = std.json.Value;

const Agent = @import("agent.zig").Agent;
const additional_tools = @import("additional_tools.zig");
const catalog_selection = @import("catalog_selection.zig");
const effort_route = @import("effort_route.zig");
const orchestrator_mode = @import("orchestrator_mode.zig");
const pricing = @import("pricing.zig");
const prompts = @import("prompts.zig");
const provider = @import("provider.zig");
const qwen_wire = @import("qwen_wire.zig");
const serde = @import("serde.zig");
const session_wake = @import("session_wake.zig");
const subagent_pin = @import("subagent_pin.zig");
const tier_ladder = @import("subagent_tier_ladder.zig");
const usage_trace = @import("usage_trace.zig");

fn mkAgent(arena: std.mem.Allocator, pid: []const u8, model: []const u8) Agent {
    return .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = pid, .kind = .openai, .auth = .bearer, .url = "", .api_key = "k", .model = model, .context = 1_048_576 },
        .messages = .init(arena),
        .sub = false,
        .label = "main",
        .out = null,
        .sys_normal = "system",
    };
}

fn parseJson(arena: std.mem.Allocator, raw: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, raw, .{ .allocate = .alloc_always });
}

test "ADR 0404: assembleOpenAI and serde deduplicate identical reasoning and reasoning_content" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var agent = mkAgent(arena, "codegraff", "qwen4-coding");

    // Gateway SSE emits both delta.reasoning and identical delta.reasoning_content.
    const root = (try agent.assembleOpenAI(
        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning\":\"check A; \",\"reasoning_content\":\"check A; \"}}]}\n" ++
            "data: {\"choices\":[{\"delta\":{\"reasoning\":\"check B\",\"reasoning_content\":\"check B\"}}]}\n" ++
            "data: {\"choices\":[{\"delta\":{\"content\":\"done\"},\"finish_reason\":\"stop\"}]}\n" ++
            "data: [DONE]\n",
    )).?;
    const msg = root.get("choices").?.array.items[0].object.get("message").?.object;
    try std.testing.expectEqualStrings("check A; check B", msg.get("reasoning_content").?.string);
    try std.testing.expect(msg.get("reasoning") == null);

    // Resumed pre-fix messages carrying identical reasoning + reasoning_content
    // drop the duplicate `reasoning` field on the wire.
    const legacy = try parseJson(arena,
        \\{"role":"assistant","content":null,"reasoning":"same chain","reasoning_content":"same chain","tool_calls":[{"id":"c1","type":"function","function":{"name":"read_file","arguments":"{}"}}]}
    );
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    try serde.writeOpenAIMessageNormalized(&s, legacy);
    const wire = aw.writer.buffered();
    const reparsed = try parseJson(arena, wire);
    try std.testing.expectEqualStrings("same chain", reparsed.object.get("reasoning_content").?.string);
    try std.testing.expect(reparsed.object.get("reasoning") == null);
    try std.testing.expectEqualStrings("", reparsed.object.get("content").?.string);
}

test "ADR 0404: qwen4-coding drops prior-turn reasoning across user turns but keeps in-turn and notice reasoning" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var agent = mkAgent(arena, "codegraff", "qwen4-coding");
    try agent.messages.append(try parseJson(arena, "{\"role\":\"user\",\"content\":\"turn 1\"}"));
    try agent.messages.append(try parseJson(arena, "{\"role\":\"assistant\",\"content\":null,\"reasoning_content\":\"turn1-step1-think\",\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"shell\",\"arguments\":\"{}\"}}]}"));
    try agent.messages.append(try parseJson(arena, "{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"ok\"}"));
    try agent.messages.append(try parseJson(arena, "{\"role\":\"assistant\",\"content\":\"turn 1 done\",\"reasoning_content\":\"turn1-final-think\"}"));
    try agent.messages.append(try parseJson(arena, "{\"role\":\"user\",\"content\":\"turn 2\"}"));
    try agent.messages.append(try parseJson(arena, "{\"role\":\"assistant\",\"content\":null,\"reasoning_content\":\"turn2-step1-think\",\"tool_calls\":[{\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]}"));
    try agent.messages.append(try parseJson(arena, "{\"role\":\"tool\",\"tool_call_id\":\"c2\",\"content\":\"file\"}"));
    // Background job notice inside turn 2 must NOT strip turn2-step1-think.
    try agent.messages.append(try session_wake.message(arena, "[job 1 exited 0]"));
    try agent.messages.append(try parseJson(arena, "{\"role\":\"assistant\",\"content\":\"checking\",\"reasoning_content\":\"turn2-step2-think\"}"));

    const body = try agent.buildBody(null, false, true, true);
    defer std.testing.allocator.free(body);
    // Turn 1 reasoning stripped; Turn 1 assistant text and tool_calls preserved.
    try std.testing.expect(std.mem.indexOf(u8, body, "turn1-step1-think") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "turn1-final-think") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"turn 1 done\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"id\":\"c1\"") != null);
    // Active Turn 2 reasoning kept on both sides of the notice.
    try std.testing.expect(std.mem.indexOf(u8, body, "turn2-step1-think") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "turn2-step2-think") != null);

    // Cached qwen4-35b-a3b keeps Turn 1 reasoning intact so its prefix cache stays warm.
    agent.provider.model = "qwen4-35b-a3b";
    const cached_body = try agent.buildBody(null, false, true, true);
    defer std.testing.allocator.free(cached_body);
    try std.testing.expect(std.mem.indexOf(u8, cached_body, "turn1-step1-think") != null);
    try std.testing.expect(std.mem.indexOf(u8, cached_body, "turn1-final-think") != null);
}

test "ADR 0404: Qwen4 effort ladder, off support, compaction off, and ultracode guard" {
    try std.testing.expect(effort_route.supportsOff("codegraff", "qwen4-coding"));
    try std.testing.expect(effort_route.supportsOff("codegraff", "qwen4-35b-a3b"));
    try std.testing.expect(!effort_route.supportsOff("omlx", "qwen4"));
    try std.testing.expect(effort_route.hidesMax("codegraff", "qwen4-coding"));
    try std.testing.expect(effort_route.hidesMax("codegraff", "qwen4-35b-a3b"));

    // qwen4-coding: default medium -> low, max/ultra/xhigh -> high, none -> none.
    try std.testing.expectEqualStrings("none", effort_route.wireEffort("codegraff", "qwen4-coding", "none"));
    try std.testing.expectEqualStrings("low", effort_route.wireEffort("codegraff", "qwen4-coding", "medium"));
    try std.testing.expectEqualStrings("high", effort_route.wireEffort("codegraff", "qwen4-coding", "high"));
    try std.testing.expectEqualStrings("high", effort_route.wireEffort("codegraff", "qwen4-coding", "ultra"));
    try std.testing.expectEqualStrings("high", effort_route.wireEffort("codegraff", "qwen4-coding", "max"));
    // Compaction runs with reasoning off.
    try std.testing.expectEqualStrings("none", effort_route.chatCompactionOrWireEffort("codegraff", "qwen4-coding", "high", true));
    // Length step-down reaches low then none.
    try std.testing.expectEqualStrings("low", effort_route.stepDownForLength("codegraff", "qwen4-coding", "high").?);
    try std.testing.expectEqualStrings("none", effort_route.stepDownForLength("codegraff", "qwen4-coding", "low").?);
    try std.testing.expect(effort_route.stepDownForLength("codegraff", "qwen4-coding", "none") == null);

    // qwen4-35b-a3b keeps medium as medium and caps ultra/max at high.
    try std.testing.expectEqualStrings("medium", effort_route.wireEffort("codegraff", "qwen4-35b-a3b", "medium"));
    try std.testing.expectEqualStrings("high", effort_route.wireEffort("codegraff", "qwen4-35b-a3b", "ultra"));
    try std.testing.expectEqualStrings("none", effort_route.wireEffort("codegraff", "qwen4-35b-a3b", "none"));

    // A saved `effort: ultra` must not auto-inject ULTRACODE MODE onto hidesMax seats.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var agent = mkAgent(arena, "codegraff", "qwen4-coding");
    agent.reasoning = .ultra;
    agent.ultracode_mode = false;
    try std.testing.expect(!prompts.ultracodeActive(&agent));
    agent.ultracode_mode = true;
    try std.testing.expect(prompts.ultracodeActive(&agent));

    // reasoning: none builds cleanly on codegraff/qwen4-coding.
    agent.reasoning = .none;
    agent.ultracode_mode = false;
    try agent.messages.append(try parseJson(arena, "{\"role\":\"user\",\"content\":\"hi\"}"));
    const body = try agent.buildBody(null, false, true, true);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"none\"") != null);
}

test "ADR 0404: Qwen additional_tools gates on cached seats and qwen4-coding workers stay local on qwen4-35b-a3b" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;

    const coding = mkAgent(arena, "codegraff", "qwen4-coding").provider;
    const fast = mkAgent(arena, "codegraff", "qwen4-35b-a3b").provider;
    // qwen4-coding enforces declared wire `tools` server-side and has no KV cache;
    // cached qwen4-35b-a3b calls announced tools and keeps its prefix cache warm.
    try std.testing.expect(!additional_tools.active(coding));
    try std.testing.expect(additional_tools.active(fast));

    const discovered = [_]pricing.ModelInfo{
        .{ .provider = "codegraff", .name = "mimo-v2.6-pro", .context = 1_048_576 },
        .{ .provider = "codegraff", .name = "mimo-v2.6-flash", .context = 1_048_576 },
        .{ .provider = "codegraff", .name = "qwen4-coding", .context = 1_048_576, .supports_reasoning = true },
        .{ .provider = "codegraff", .name = "qwen4-35b-a3b", .context = 1_048_576, .supports_reasoning = true },
    };
    try std.testing.expect(pricing.activateProviderModels(arena, "codegraff", &discovered));

    // Even when a flat-rate subscription is signed in, Qwen4 tier asks stay local
    // on qwen4-35b-a3b instead of hopping to another provider's small rung.
    const bench_priors = @import("bench_priors.zig");
    const saved_keys = bench_priors.g_keys;
    defer bench_priors.g_keys = saved_keys;
    var keys: provider.Keys = .{ .values = @splat(null) };
    _ = keys.set("codegraff", "cg-token", .login);
    _ = keys.set("chatgpt-new", "plan-token", .login);
    bench_priors.g_keys = &keys;
    try std.testing.expect(subagent_pin.subscriptionRung(.small, null, coding) == null);
    const resolved_small = subagent_pin.resolve(coding, .{ .tier = .small });
    try std.testing.expectEqualStrings("codegraff", resolved_small.provider.?.id);
    try std.testing.expectEqualStrings("qwen4-35b-a3b", resolved_small.provider.?.model);

    const ladder = tier_ladder.forModel("codegraff", "qwen4-coding") orelse return error.MissingQwenLadder;
    try std.testing.expectEqualStrings("qwen4-coding", ladder.frontier);
    try std.testing.expectEqualStrings("qwen4-35b-a3b", ladder.small.?);

    const exec = orchestrator_mode.resolveExecutor(coding, .medium) orelse return error.MissingQwenExecutor;
    try std.testing.expectEqualStrings("codegraff", exec.id);
    try std.testing.expectEqualStrings("qwen4-35b-a3b", exec.model);
    try std.testing.expect(orchestrator_mode.resolveExecutor(fast, .medium) == null);
}

test "ADR 0404: bare --model qwen4-35b-a3b loads codegraff when nanoattention is unkeyed" {
    var keys: provider.Keys = .{ .values = @splat(null) };
    _ = keys.set("codegraff", "cg-token", .login);
    // nanoattention is unkeyed: codegraff must be allowed to load its catalog.
    try std.testing.expect(catalog_selection.startupMayUse(keys, "codegraff", "qwen4-35b-a3b", null));
    // Explicit provider prefix still narrows strictly.
    try std.testing.expect(!catalog_selection.startupMayUse(keys, "codegraff", "nanoattention/qwen4-35b-a3b", null));
    // Once nanoattention is keyed, bare qwen4-35b-a3b already has a keyed baked row.
    _ = keys.set("nanoattention", "local", .environment);
    try std.testing.expect(!catalog_selection.startupMayUse(keys, "codegraff", "qwen4-35b-a3b", null));
}

test "ADR 0404: usage_trace records OpenAI-chat completion_tokens_details.reasoning_tokens" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Sink = struct {
        last_reasoning: ?i64 = null,
        pub fn write(self: *@This(), event: anytype) void {
            self.last_reasoning = event.reasoning_tokens;
        }
        pub fn elapsedMs(_: *@This()) i64 {
            return 0;
        }
    };
    var agent = mkAgent(arena, "codegraff", "qwen4-coding");
    agent.sub = true;
    var sink: Sink = .{};

    const chat_resp = try parseJson(arena,
        \\{"usage":{"prompt_tokens":100,"completion_tokens":50,"total_tokens":150,"completion_tokens_details":{"reasoning_tokens":33}}}
    );
    agent.recordUsage(chat_resp.object, 400);
    usage_trace.emit(&sink, "main", false, "qwen4-coding");
    try std.testing.expectEqual(@as(?i64, 33), sink.last_reasoning);

    const flat_resp = try parseJson(arena,
        \\{"usage":{"prompt_tokens":100,"completion_tokens":20,"total_tokens":120,"reasoning_tokens":17}}
    );
    agent.recordUsage(flat_resp.object, 400);
    usage_trace.emit(&sink, "main", false, "qwen4-35b-a3b");
    try std.testing.expectEqual(@as(?i64, 17), sink.last_reasoning);
}
