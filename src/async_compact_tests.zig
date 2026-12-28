//! Tests for preemptive background compaction (`async_compact.zig`):
//! cache-preserving request shapes across all 5 provider modes, Anthropic
//! no-tail-`cache_control`, delta-tail adoption, invalidation, and guards.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Agent = @import("agent.zig").Agent;
const Provider = @import("provider.zig").Provider;
const async_compact = @import("async_compact.zig");

fn msg(a: Allocator, role: []const u8, text: []const u8) !Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(a, "role", .{ .string = role });
    try m.put(a, "content", .{ .string = text });
    return .{ .object = m };
}

fn fixture(a: Allocator, p: Provider) !Agent {
    var messages = std.json.Array.init(a);
    try messages.append(try msg(a, "user", "first request"));
    try messages.append(try msg(a, "assistant", "first reply"));
    try messages.append(try msg(a, "user", "second request"));
    try messages.append(try msg(a, "assistant", "second reply"));
    return .{
        .gpa = std.testing.allocator,
        .arena = a,
        .io = std.testing.io,
        .client = undefined,
        .provider = p,
        .messages = messages,
        .sub = false,
        .label = "main",
        .out = null,
        .sys_normal = "system prompt",
        .request_started = Io.Timestamp.now(std.testing.io, .awake),
    };
}

fn fakeSummaryAnthropic(gpa: Allocator, _: Io, _: Provider, _: []const u8, _: ?[]const u8) anyerror![]u8 {
    return gpa.dupe(u8, "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"Summary: kept first and second requests verbatim with exact context details for the next turn.\"}]}");
}

fn fakeSummaryOpenAI(gpa: Allocator, _: Io, _: Provider, _: []const u8, _: ?[]const u8) anyerror![]u8 {
    return gpa.dupe(u8, "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Summary: kept first and second requests verbatim with exact context details for the next turn.\"}}]}");
}

fn fakeStandalone(gpa: Allocator, _: Io, _: Provider, _: []const u8, _: ?[]const u8) anyerror![]u8 {
    return gpa.dupe(u8, "{\"output\":[{\"type\":\"compaction\",\"encrypted_content\":\"enc-blob-1\"}]}");
}

fn fakeInStream(gpa: Allocator, _: Io, _: Provider, _: []const u8, _: ?[]const u8) anyerror![]u8 {
    return gpa.dupe(u8, "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"compaction\",\"encrypted_content\":\"enc-stream-1\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{}}\n\n");
}

test "async_compact: env and settings parsing with safe clamps" {
    defer async_compact.resetForTest();
    async_compact.applyEnv("1", "72%");
    try std.testing.expect(async_compact.enabled);
    try std.testing.expectEqual(@as(u8, 72), async_compact.trigger_pct);
    try std.testing.expectEqual(@as(u64, 72_000), async_compact.prewarmThreshold(100_000));
    try std.testing.expect(async_compact.parsePct("49") == null);
    try std.testing.expect(async_compact.parsePct("99") == null);
    async_compact.applyEnv("0", null);
    try std.testing.expect(!async_compact.enabled);
    async_compact.cli_set = true;
    async_compact.enabled = true;
    async_compact.applyEnv("0", null);
    try std.testing.expect(async_compact.enabled);
}

test "async_compact: selectMode chooses the right cache-preserving mode per provider" {
    defer async_compact.resetForTest();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var claude = try fixture(a, .{ .id = "anthropic", .kind = .anthropic, .auth = .x_api_key, .url = "", .api_key = "k", .model = "claude-sonnet-5-5", .context = 1_000_000 });
    try std.testing.expectEqual(async_compact.Mode.fork_summary, async_compact.selectMode(&claude));

    var deepseek = try fixture(a, .{ .id = "codegraff", .kind = .openai, .auth = .bearer, .url = "", .api_key = "k", .model = "deepseek-v4-flash", .context = 256_000 });
    try std.testing.expectEqual(async_compact.Mode.fork_summary, async_compact.selectMode(&deepseek));

    var openai_resp = try fixture(a, .{ .id = "openai", .kind = .responses, .auth = .bearer, .url = "https://api.openai.com/v1/responses", .api_key = "k", .model = "gpt-5.6", .context = 400_000 });
    try std.testing.expectEqual(async_compact.Mode.standalone_responses, async_compact.selectMode(&openai_resp));

    var codex = try fixture(a, .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "https://chatgpt.com/backend-api/codex/responses", .api_key = "k", .model = "gpt-5.6-sol", .context = 400_000 });
    try std.testing.expectEqual(async_compact.Mode.instream_responses, async_compact.selectMode(&codex));

    var xai = try fixture(a, .{ .id = "xai", .kind = .responses, .auth = .bearer, .url = "https://api.x.ai/v1/responses", .api_key = "k", .model = "grok-4.6", .context = 256_000 });
    try std.testing.expectEqual(async_compact.Mode.plain_summary, async_compact.selectMode(&xai));

    // Subagents never run background prewarm compaction.
    claude.sub = true;
    try std.testing.expectEqual(async_compact.Mode.none, async_compact.selectMode(&claude));
}

test "async_compact: Anthropic fork keeps prefix byte-identical and drops tail cache_control" {
    defer async_compact.resetForTest();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var agent = try fixture(a, .{ .id = "anthropic", .kind = .anthropic, .auth = .x_api_key, .url = "", .api_key = "k", .model = "claude-sonnet-5-5", .context = 1_000_000 });
    const catalog = "[{\"name\":\"bash\",\"description\":\"\",\"input_schema\":{\"type\":\"object\"}}]";
    agent.tools_anthropic = catalog;
    const live = try agent.buildBody(catalog, false, false, false);
    defer std.testing.allocator.free(live);

    const req = try async_compact.buildRequest(&agent, a, .fork_summary, agent.messages.items.len);
    defer {
        std.testing.allocator.free(req.body);
        if (req.conv) |c| std.testing.allocator.free(c);
    }
    const cut = std.mem.indexOf(u8, live, "\"messages\"").?;
    try std.testing.expectEqualStrings(live[0..cut], req.body[0..cut]);
    // System breakpoint stays, live prior-user breakpoint stays, NO breakpoint on appended summary instruction.
    const last_cc = std.mem.lastIndexOf(u8, req.body, "\"cache_control\"").?;
    const summary_at = std.mem.indexOf(u8, req.body, "Summarize this entire conversation").?;
    try std.testing.expect(last_cc < summary_at);
}

test "async_compact: OpenAI Chat fork keeps prefix and session reasoning effort" {
    defer async_compact.resetForTest();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var agent = try fixture(a, .{ .id = "deepseek", .kind = .openai, .auth = .bearer, .url = "", .api_key = "k", .model = "deepseek-v4-pro", .context = 256_000 });
    agent.reasoning = .high;
    const catalog = "[{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"description\":\"\",\"parameters\":{\"type\":\"object\"}}}]";
    agent.tools_openai = catalog;
    const live = try agent.buildBody(catalog, false, false, false);
    defer std.testing.allocator.free(live);

    const req = try async_compact.buildRequest(&agent, a, .fork_summary, agent.messages.items.len);
    defer {
        std.testing.allocator.free(req.body);
        if (req.conv) |c| std.testing.allocator.free(c);
    }
    const cut = std.mem.indexOf(u8, live, "],\"prompt_cache_key\"").?;
    try std.testing.expectEqualStrings(live[0..cut], req.body[0..cut]);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "\"reasoning_effort\":\"high\"") != null);
}

test "async_compact: Codex in-stream request keeps tools, store:false, and compact_threshold:1000" {
    defer async_compact.resetForTest();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var agent = try fixture(a, .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "https://chatgpt.com/backend-api/codex/responses", .api_key = "k", .model = "gpt-5.6-sol", .context = 400_000 });
    const req = try async_compact.buildRequest(&agent, a, .instream_responses, agent.messages.items.len);
    defer {
        std.testing.allocator.free(req.body);
        if (req.conv) |c| std.testing.allocator.free(c);
    }
    try std.testing.expect(std.mem.indexOf(u8, req.body, "\"store\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "\"compact_threshold\":1000") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "\"tool_choice\":\"none\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "previous_response_id") == null);
}

test "async_compact: background summary adopts with concurrent delta tail and rejects stale state" {
    defer async_compact.resetForTest();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var agent = try fixture(a, .{ .id = "anthropic", .kind = .anthropic, .auth = .x_api_key, .url = "", .api_key = "k", .model = "claude-sonnet-5-5", .context = 100_000 });
    defer @import("prompts.zig").resetSessionCompacted(&agent, a);
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.last_context_tokens = 70_000; // >= 68k (85% of 80k), < 80k
    async_compact.enabled = true;
    async_compact.test_send = fakeSummaryAnthropic;

    async_compact.maybeStart(&agent);
    try std.testing.expect(async_compact.hasPendingForTest(&agent));
    // Simulate a new turn appending after the background snapshot started.
    try agent.messages.append(try msg(a, "user", "delta follow-up"));
    try agent.messages.append(try msg(a, "assistant", "delta reply"));
    try std.testing.expect(async_compact.tryAdopt(&agent));
    try std.testing.expect(!async_compact.hasPendingForTest(&agent));
    const joined = try std.json.Stringify.valueAlloc(a, Value{ .array = agent.messages }, .{});
    try std.testing.expect(std.mem.indexOf(u8, joined, "Summary: kept first and second") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "delta follow-up") != null);
    try std.testing.expectEqual(@as(u32, 1), agent.history_rewrites);

    // Invalidated when provider model changes before adoption.
    // Append one more turn so the freshly compacted history reaches >= 4 items again.
    try agent.messages.append(try msg(a, "user", "third request"));
    try agent.messages.append(try msg(a, "assistant", "third reply"));
    agent.provider.id = "openai";
    agent.provider.kind = .openai;
    agent.provider.model = "gpt-5.6";
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.last_context_tokens = 70_000;
    async_compact.test_send = fakeSummaryOpenAI;
    async_compact.maybeStart(&agent);
    try std.testing.expect(async_compact.hasPendingForTest(&agent));
    agent.provider.model = "other-model";
    try std.testing.expect(!async_compact.tryAdopt(&agent));
    try std.testing.expect(!async_compact.hasPendingForTest(&agent));
}

test "async_compact: standalone and in-stream responses adopt encrypted blobs with delta tail" {
    defer async_compact.resetForTest();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var agent = try fixture(a, .{ .id = "openai", .kind = .responses, .auth = .bearer, .url = "https://api.openai.com/v1/responses", .api_key = "k", .model = "gpt-5.6", .context = 100_000 });
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.last_context_tokens = 70_000;
    async_compact.enabled = true;
    async_compact.test_send = fakeStandalone;
    async_compact.maybeStart(&agent);
    try agent.messages.append(try msg(a, "user", "after snapshot"));
    try std.testing.expect(async_compact.tryAdopt(&agent));
    try std.testing.expectEqual(@as(usize, 2), agent.messages.items.len);
    try std.testing.expectEqualStrings("compaction", agent.messages.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("after snapshot", agent.messages.items[1].object.get("content").?.string);

    var codex = try fixture(a, .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "https://chatgpt.com/backend-api/codex/responses", .api_key = "k", .model = "gpt-5.6-sol", .context = 100_000 });
    codex.context_local_tokens = codex.fullRequestEstimateTokens();
    codex.last_context_tokens = 70_000;
    async_compact.test_send = fakeInStream;
    async_compact.maybeStart(&codex);
    try std.testing.expect(async_compact.tryAdopt(&codex));
    try std.testing.expectEqualStrings("compaction", codex.messages.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("enc-stream-1", codex.messages.items[0].object.get("encrypted_content").?.string);
}
