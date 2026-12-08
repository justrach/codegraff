//! Claude Agent (ADR 0309): wire and history facts, no child process.

const std = @import("std");
const Value = std.json.Value;
const wire = @import("claude_agent_wire.zig");
const history = @import("claude_agent_history.zig");

fn parse(a: std.mem.Allocator, json: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, json, .{ .allocate = .alloc_always });
}

fn has(argv: []const []const u8, flag: []const u8) ?usize {
    for (argv, 0..) |arg, i| if (std.mem.eql(u8, arg, flag)) return i;
    return null;
}

test "claude-agent argv: built-ins off, graff's tools the only allowed ones, no saved session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try wire.argv(a, .{ .exe = "claude", .model = "sonnet", .effort = "high", .has_tools = true });
    try std.testing.expectEqualStrings("", argv[has(argv, "--tools").? + 1]);
    try std.testing.expectEqualStrings("mcp__graff__*", argv[has(argv, "--allowedTools").? + 1]);
    try std.testing.expectEqualStrings("dontAsk", argv[has(argv, "--permission-mode").? + 1]);
    try std.testing.expectEqualStrings("", argv[has(argv, "--setting-sources").? + 1]);
    try std.testing.expectEqualStrings("high", argv[has(argv, "--effort").? + 1]);
    try std.testing.expectEqualStrings("sonnet", argv[has(argv, "--model").? + 1]);
    try std.testing.expect(has(argv, "--no-session-persistence") != null);
    try std.testing.expect(has(argv, "--strict-mcp-config") != null);
    const cfg = try parse(a, argv[has(argv, "--mcp-config").? + 1]);
    try std.testing.expectEqualStrings("sdk", cfg.object.get("mcpServers").?.object.get("graff").?.object.get("type").?.string);
    // A tool-less side call offers no server at all.
    const bare = try wire.argv(a, .{ .exe = "claude", .model = "haiku", .effort = null, .has_tools = false });
    try std.testing.expect(has(bare, "--mcp-config") == null and has(bare, "--allowedTools") == null and has(bare, "--effort") == null);
}

test "claude-agent initialize: graff's prompt replaces Claude Code's, or is appended to it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = try parse(a, try wire.initRequest(a, "i1", .graff, "You are graff.", true));
    const r = own.object.get("request").?.object;
    try std.testing.expectEqualStrings("initialize", r.get("subtype").?.string);
    try std.testing.expectEqualStrings("You are graff.", r.get("systemPrompt").?.array.items[0].string);
    try std.testing.expectEqualStrings("graff", r.get("sdkMcpServers").?.array.items[0].string);
    try std.testing.expect(r.get("appendSystemPrompt") == null);
    const appended = try parse(a, try wire.initRequest(a, "i2", .claude, "You are graff.", false));
    const r2 = appended.object.get("request").?.object;
    try std.testing.expectEqualStrings("You are graff.", r2.get("appendSystemPrompt").?.string);
    try std.testing.expect(r2.get("systemPrompt") == null and r2.get("sdkMcpServers") == null);
    try std.testing.expectEqual(wire.PromptMode.claude, wire.promptMode("append"));
    try std.testing.expectEqual(wire.PromptMode.graff, wire.promptMode(null));
}

test "claude-agent user line: client-composed, so Claude Code adds no command parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try parse(a, try wire.userLine(a, .{ .string = "/compact hi" }));
    try std.testing.expectEqualStrings("user", line.object.get("type").?.string);
    try std.testing.expect(line.object.get("client_composed").?.bool);
    try std.testing.expectEqualStrings("/compact hi", line.object.get("message").?.object.get("content").?.string);
}

test "claude-agent classify: stream events, held tool calls, results; subagent events skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ev = try wire.classify(a, "{\"type\":\"stream_event\",\"parent_tool_use_id\":null,\"event\":{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"mcp__graff__read_file\",\"input\":{}}}}");
    var event = ev.event;
    try std.testing.expectEqual(wire.ToolUseKind.graff, wire.unprefixToolUse(&event));
    try std.testing.expectEqualStrings("read_file", event.object.get("content_block").?.object.get("name").?.string);
    const bare_ev = try wire.classify(a, "{\"type\":\"stream_event\",\"parent_tool_use_id\":null,\"event\":{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_bare\",\"name\":\"shell\",\"input\":{}}}}");
    var bare = bare_ev.event;
    try std.testing.expectEqual(wire.ToolUseKind.foreign, wire.unprefixToolUse(&bare));
    try std.testing.expectEqual(@as(?i64, 1), wire.blockIndex(bare));
    const nested = try wire.classify(a, "{\"type\":\"stream_event\",\"parent_tool_use_id\":\"toolu_0\",\"event\":{\"type\":\"message_start\"}}");
    try std.testing.expect(nested == .ignore);
    const call = try wire.classify(a, "{\"type\":\"control_request\",\"request_id\":\"r9\",\"request\":{\"subtype\":\"mcp_message\",\"server_name\":\"graff\",\"message\":{\"method\":\"tools/call\",\"params\":{\"name\":\"read_file\",\"arguments\":{},\"_meta\":{\"claudecode/toolUseId\":\"toolu_1\"}},\"jsonrpc\":\"2.0\",\"id\":2}}}");
    try std.testing.expectEqualStrings("r9", call.control.request_id);
    try std.testing.expectEqualStrings("mcp_message", call.control.subtype);
    const failed = try wire.classify(a, "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"Not logged in · Please run /login\"}");
    try std.testing.expect(failed.result.is_error);
    const ok = try wire.classify(a, "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"done\"}");
    try std.testing.expect(!ok.result.is_error);
    try std.testing.expect(try wire.classify(a, "not json") == .ignore);
    const resp = try wire.classify(a, "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"graff_init\",\"response\":{\"claude_code_version\":\"2.1.304\"}}}");
    try std.testing.expect(resp.response.ok);
}

test "claude-agent MCP: a new tool list is announced with list_changed, never a server reset (ADR 0311)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const init = try parse(a, try wire.initializeResult(a, "2025-06-18"));
    const caps = init.object.get("capabilities").?.object.get("tools").?.object;
    try std.testing.expect(caps.get("listChanged").?.bool);
    const req = try parse(a, wire.tools_changed_request);
    try std.testing.expectEqualStrings("mcp_message", req.object.get("subtype").?.string);
    try std.testing.expectEqualStrings(wire.server_name, req.object.get("server_name").?.string);
    const msg = req.object.get("message").?.object;
    try std.testing.expectEqualStrings("notifications/tools/list_changed", msg.get("method").?.string);
    try std.testing.expect(msg.get("id") == null); // a notification: Claude Code answers with a tools/list
    const src = @embedFile("claude_agent.zig");
    try std.testing.expect(std.mem.indexOf(u8, src, "\\\"servers\\\":{}") == null);
}

test "claude-agent MCP: tools/list renames input_schema; a tool_result becomes MCP content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = try parse(a, "[{\"name\":\"shell\",\"description\":\"run\",\"input_schema\":{\"type\":\"object\"}}]");
    const listed = try parse(a, try wire.toolsList(a, tools));
    const t0 = listed.object.get("tools").?.array.items[0].object;
    try std.testing.expectEqualStrings("shell", t0.get("name").?.string);
    try std.testing.expectEqualStrings("object", t0.get("inputSchema").?.object.get("type").?.string);
    const block = try parse(a, "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"is_error\":true,\"content\":[{\"type\":\"text\",\"text\":\"boom\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/jpeg\",\"data\":\"AAAA\"}}]}");
    const result = try parse(a, try wire.toolResult(a, block.object, "steer: also check tests", &.{}));
    const content = result.object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), content.len);
    try std.testing.expectEqualStrings("boom", content[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("image/jpeg", content[1].object.get("mimeType").?.string);
    try std.testing.expectEqualStrings("steer: also check tests", content[2].object.get("text").?.string);
    try std.testing.expect(result.object.get("isError").?.bool);
    const reply = try parse(a, try wire.mcpReply(a, "r9", "2", "{\"content\":[]}"));
    const mcp = reply.object.get("response").?.object.get("response").?.object.get("mcp_response").?.object;
    try std.testing.expectEqual(@as(i64, 2), mcp.get("id").?.integer);
}

test "claude-agent env: Claude Code's session identity never reaches the child" {
    try std.testing.expect(wire.dropsEnv("CLAUDECODE"));
    try std.testing.expect(wire.dropsEnv("CLAUDE_CODE_ENTRYPOINT"));
    try std.testing.expect(wire.dropsEnv("CLAUDE_CODE_SIMPLE"));
    try std.testing.expect(wire.dropsEnv("MCP_TOOL_TIMEOUT"));
    try std.testing.expect(wire.dropsEnv("CLAUDE_CODE_MESSAGING_SOCKET"));
    try std.testing.expect(!wire.dropsEnv("CLAUDE_CONFIG_DIR"));
    try std.testing.expect(!wire.dropsEnv("CLAUDE_CODE_OAUTH_TOKEN"));
    try std.testing.expect(!wire.dropsEnv("CLAUDE_CODE_USE_BEDROCK"));
    try std.testing.expect(!wire.dropsEnv("PATH"));
}

test "claude-agent version floor" {
    try std.testing.expect(wire.atLeast("2.1.304", wire.min_version));
    try std.testing.expect(wire.atLeast("2.1.248", wire.min_version));
    try std.testing.expect(!wire.atLeast("2.1.247", wire.min_version));
    try std.testing.expect(wire.atLeast("3.0.0-beta", wire.min_version));
    try std.testing.expect(!wire.atLeast("2.0.999", wire.min_version));
    try std.testing.expectEqualStrings("max", wire.effortFlag("ultra").?);
    try std.testing.expectEqualStrings("sonnet", wire.modelArg("claude-agent-sonnet"));
    try std.testing.expectEqualStrings("claude-opus-5-5[1m]", wire.modelArg("claude-opus-5-5[1m]"));
    try std.testing.expect(wire.effortFlag("none") == null);
}

test "claude-agent compaction mid tool loop: the summary request is the prompt, never checkpoint to continue" {
    // Compaction runs on a fresh tools-off process. Cut mid loop, its history
    // ends on tool results (or a call) and then the summary request. Folding
    // the request into the checkpoint and adding "Continue from where the
    // checkpoint ends." made the model carry on with the task, or ask the
    // user a question, and that text was installed as the "summary".
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = "Write a handoff summary of the conversation so far.";
    const shapes = [_][]const u8{
        \\[{"role":"user","content":"fix the bug"},
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"read_file","input":{"path":"a.zig"}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"fn main() {}"}]},
        \\ {"role":"user","content":"Write a handoff summary of the conversation so far."}]
        ,
        \\[{"role":"user","content":"fix the bug"},
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"read_file","input":{"path":"a.zig"}}]},
        \\ {"role":"user","content":"Write a handoff summary of the conversation so far."}]
        ,
    };
    for (shapes) |shape| {
        const msgs = try parse(a, shape);
        const blocks = (try history.freshContent(a, msgs.array.items)).array.items;
        try std.testing.expectEqual(@as(usize, 2), blocks.len);
        const cp = blocks[0].object.get("text").?.string;
        try std.testing.expect(std.mem.indexOf(u8, cp, "read_file") != null);
        try std.testing.expect(std.mem.indexOf(u8, cp, request) == null);
        try std.testing.expectEqualStrings(request, blocks[1].object.get("text").?.string);
    }
}

test "claude-agent fresh session: earlier history is a checkpoint, the prompt keeps its blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try parse(a,
        \\[{"role":"user","content":"fix the bug"},
        \\ {"role":"assistant","content":[{"type":"thinking","thinking":"secret","signature":"s"},{"type":"tool_use","id":"t1","name":"read_file","input":{"path":"a.zig"}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"fn main() {}"}]},
        \\ {"role":"assistant","content":[{"type":"text","text":"done"}]},
        \\ {"role":"user","content":[{"type":"text","text":"now add a test","cache_control":{"type":"ephemeral"}}]}]
    );
    const content = try history.freshContent(a, msgs.array.items);
    const blocks = content.array.items;
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    const cp = blocks[0].object.get("text").?.string;
    try std.testing.expect(std.mem.startsWith(u8, cp, "<conversation-checkpoint>"));
    try std.testing.expect(std.mem.indexOf(u8, cp, "<tool_call name=\"read_file\" id=\"t1\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, cp, "fn main() {}") != null);
    try std.testing.expect(std.mem.indexOf(u8, cp, "secret") == null); // no thinking text
    try std.testing.expectEqualStrings("now add a test", blocks[1].object.get("text").?.string);
    try std.testing.expect(blocks[1].object.get("cache_control") == null);
    // A prompt followed by graff's own notice is still the prompt, not history.
    const noticed = try parse(a,
        \\[{"role":"user","content":"spawn two workers"},{"role":"user","content":"Already loaded for this turn: subagent."}]
    );
    const fresh = try history.freshContent(a, noticed.array.items);
    try std.testing.expectEqual(@as(usize, 2), fresh.array.items.len);
    try std.testing.expectEqualStrings("spawn two workers", fresh.array.items[0].object.get("text").?.string);
    // Ending on tool results (a restart mid-loop): everything is checkpoint.
    const mid = try history.freshContent(a, msgs.array.items[0..3]);
    try std.testing.expectEqual(@as(usize, 2), mid.array.items.len);
    try std.testing.expect(std.mem.startsWith(u8, mid.array.items[1].object.get("text").?.string, "Continue"));
}

test "claude-agent delta: Claude's own reply is skipped; results and a new prompt are told apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tool_step = try parse(a,
        \\[{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"shell","input":{}},{"type":"tool_use","id":"t2","name":"shell","input":{}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"a"},{"type":"tool_result","tool_use_id":"t2","content":"b"},{"type":"text","text":"<reminder>"}]}]
    );
    const d = (try history.delta(a, tool_step.array.items)).?;
    try std.testing.expectEqual(@as(usize, 2), d.results.len);
    try std.testing.expectEqualStrings("t2", d.results[1].id);
    try std.testing.expectEqualStrings("<reminder>", d.extra_text);
    try std.testing.expect(d.user == null);
    const next = try parse(a,
        \\[{"role":"assistant","content":[{"type":"text","text":"done"}]},{"role":"user","content":"thanks, now B"}]
    );
    const d2 = (try history.delta(a, next.array.items)).?;
    try std.testing.expectEqual(@as(usize, 0), d2.results.len);
    try std.testing.expectEqualStrings("thanks, now B", d2.user.?.array.items[0].object.get("text").?.string);
    // An assistant message graff injected after the reply: not a live shape.
    const odd = try parse(a,
        \\[{"role":"assistant","content":"x"},{"role":"assistant","content":"y"},{"role":"user","content":"z"}]
    );
    try std.testing.expect(try history.delta(a, odd.array.items) == null);
    try std.testing.expect(try history.delta(a, next.array.items[0..1]) == null);
}

test "claude-agent history hash: a grown history keeps its prefix identity, a rewrite does not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try parse(a, "[{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"assistant\",\"content\":\"b\"}]");
    const two = try parse(a, "[{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"assistant\",\"content\":\"b\"},{\"role\":\"user\",\"content\":\"c\"}]");
    const edited = try parse(a, "[{\"role\":\"user\",\"content\":\"A\"},{\"role\":\"assistant\",\"content\":\"b\"}]");
    try std.testing.expectEqual(history.hashMessages(a, one.array.items), history.hashMessages(a, two.array.items[0..2]));
    try std.testing.expect(history.hashMessages(a, one.array.items) != history.hashMessages(a, edited.array.items));
}

test "claude-agent routing: once chosen it is the Claude plan; otherwise Claude names stay on anthropic" {
    const provider = @import("provider.zig");
    var keys: provider.Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("anthropic", "sk-ant-test", .environment));
    try std.testing.expectEqualStrings("anthropic", (try keys.providerFor("claude-opus-5-5")).id);
    try std.testing.expect(keys.set("claude-agent", "claude", .login));
    const opus = try keys.providerFor("claude-opus-5-5");
    try std.testing.expectEqualStrings("claude-agent", opus.id);
    try std.testing.expectEqualStrings("claude-agent", (try keys.providerFor("claude-opus-5")).id);
    try std.testing.expectEqualStrings("claude-opus-5-5", wire.modelArg(opus.model));
    // The first aliases still work, and still mean Claude Code's alias.
    const alias = try keys.providerFor("claude-agent-opus");
    try std.testing.expectEqualStrings("claude-agent", alias.id);
    try std.testing.expectEqualStrings("opus", wire.modelArg(alias.model));
    // A Claude model Claude Agent does not list keeps its own route.
    try std.testing.expectEqualStrings("anthropic", (try keys.providerFor("claude-opus-4-8")).id);
    try std.testing.expectEqualStrings("anthropic", (try keys.providerById("anthropic", "claude-opus-5-5")).id);
}

test "claude-agent: a prompt after a call's result keeps its image, fresh or live (#1792)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The turn ended on attempt_completion; the user then sent a screenshot.
    const msgs = try parse(a,
        \\[{"role":"user","content":"build it"},
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"attempt_completion","input":{}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"completion recorded"}]},
        \\ {"role":"user","content":[{"type":"text","text":"what is that?"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}]}]
    );
    const fresh = (try history.freshContent(a, msgs.array.items)).array.items;
    try std.testing.expectEqual(@as(usize, 3), fresh.len);
    const cp = fresh[0].object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, cp, "completion recorded") != null);
    try std.testing.expect(std.mem.indexOf(u8, cp, "what is that?") == null);
    try std.testing.expect(std.mem.indexOf(u8, cp, "[image]") == null);
    try std.testing.expectEqualStrings("what is that?", fresh[1].object.get("text").?.string);
    try std.testing.expectEqualStrings("image", fresh[2].object.get("type").?.string);

    // A live session waiting on that call: the image rides with the result.
    const d = (try history.delta(a, msgs.array.items[1..])).?;
    try std.testing.expectEqual(@as(usize, 1), d.results.len);
    try std.testing.expectEqualStrings("what is that?", d.extra_text);
    try std.testing.expectEqual(@as(usize, 1), d.extra_images.len);
    const wire_out = try wire.toolResult(a, d.results[0].block, d.extra_text, d.extra_images);
    try std.testing.expect(std.mem.indexOf(u8, wire_out, "[image]") == null);
    const result = try parse(a, wire_out);
    const items = result.object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("image", items[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", items[2].object.get("data").?.string);
    try std.testing.expectEqualStrings("image/png", items[2].object.get("mimeType").?.string);
}

test "claude-agent: earlier images survive an interrupted turn as real image blocks within budget (#1810)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved_budget = history.checkpoint_image_budget;
    defer history.checkpoint_image_budget = saved_budget;

    const msgs = try parse(a,
        \\[{"role":"user","content":[{"type":"text","text":"here is the screenshot"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"EARLY_PNG"}}]},
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"read_file","input":{"path":"a.zig"}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"captured"},{"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"TOOL_JPG"}}]}]},
        \\ {"role":"user","content":"wait, check the header instead"}]
    );
    const fresh = (try history.freshContent(a, msgs.array.items)).array.items;
    try std.testing.expectEqual(@as(usize, 4), fresh.len);
    const cp = fresh[0].object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, cp, "[image]") == null);
    try std.testing.expect(std.mem.indexOf(u8, cp, "[image #1 attached]") != null);
    try std.testing.expect(std.mem.indexOf(u8, cp, "[image #2 attached]") != null);
    try std.testing.expectEqualStrings("image", fresh[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("EARLY_PNG", fresh[1].object.get("source").?.object.get("data").?.string);
    try std.testing.expectEqualStrings("image", fresh[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("TOOL_JPG", fresh[2].object.get("source").?.object.get("data").?.string);
    try std.testing.expectEqualStrings("wait, check the header instead", fresh[3].object.get("text").?.string);

    // Tight budget keeps the newest image and explains why the older one was omitted.
    history.checkpoint_image_budget = "TOOL_JPG".len;
    const bounded = (try history.freshContent(a, msgs.array.items)).array.items;
    try std.testing.expectEqual(@as(usize, 3), bounded.len);
    const cp_bounded = bounded[0].object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, cp_bounded, "[image omitted: exceeded checkpoint size budget]") != null);
    try std.testing.expect(std.mem.indexOf(u8, cp_bounded, "[image #1 attached]") != null);
    try std.testing.expectEqualStrings("TOOL_JPG", bounded[1].object.get("source").?.object.get("data").?.string);
}

test "#1870: claude-agent drops inherited CLAUDE_CODE_USER_EMAIL alongside enclosing session vars" {
    try std.testing.expect(wire.dropsEnv("CLAUDE_CODE_USER_EMAIL"));
    try std.testing.expect(wire.dropsEnv("CLAUDECODE"));
    try std.testing.expect(!wire.dropsEnv("CLAUDE_CONFIG_DIR"));
}

test "claude_agent_wire classifies rate_limit_event into .rate_limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const line = try wire.classify(arena.allocator(),
        \\{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1800000000,"rateLimitType":"fable","utilization":0.95,"overageStatus":"rejected"}}
    );
    switch (line) {
        .rate_limit => |rl| {
            try std.testing.expectEqualStrings("rejected", rl.status);
            try std.testing.expectEqual(@as(?i64, 1800000000), rl.resets_at);
            try std.testing.expectEqualStrings("fable", rl.rate_limit_type);
            try std.testing.expectApproxEqAbs(@as(f64, 0.95), rl.utilization.?, 0.001);
            try std.testing.expectEqualStrings("rejected", rl.overage_status.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

// Held sessions (ADR 0352): idle means nothing in flight. These Sessions are
// never started or stopped; the rule reads only `used_ms`, `awaiting` and
// `pending`.
const session = @import("claude_agent_session.zig");
const min = std.time.ms_per_min;
const at: i64 = 10 * std.time.ms_per_hour;

fn heldSession(used_ms: i64, awaiting: bool, pending: []session.Pending) session.Session {
    var s: session.Session = undefined;
    s.used_ms = used_ms;
    s.awaiting = awaiting;
    s.pending = .empty;
    s.pending.items = pending;
    return s;
}

test "claude-agent session: a call open past five minutes is not stale at request time (ADR 0352)" {
    var open = [_]session.Pending{.{ .request_id = @constCast("r1"), .rpc_id = @constCast("1"), .tool_use_id = @constCast("toolu_1") }};
    // The step stopped for graff's tool, whose tools/call is not read yet.
    const stopped = heldSession(at - 6 * min, true, &.{});
    try std.testing.expectEqual(@as(?session.Reap, null), session.stale(&stopped, at));
    // Claude Code's tools/call already held.
    const asked = heldSession(at - 30 * min, false, &open);
    try std.testing.expectEqual(@as(?session.Reap, null), session.stale(&asked, at));
}

test "claude-agent session: another session's sweep keeps busy sessions and stops idle ones (ADR 0352)" {
    const gpa = std.testing.allocator;
    var open = [_]session.Pending{.{ .request_id = @constCast("r1"), .rpc_id = @constCast("1"), .tool_use_id = @constCast("toolu_1") }};
    var idle = heldSession(at - 6 * min, false, &.{});
    var stopped = heldSession(at - 6 * min, true, &.{});
    var asked = heldSession(at - 6 * min, false, &open);
    var fresh = heldSession(at - 4 * min, false, &.{});
    var held: session.Held = .empty;
    defer held.deinit(gpa);
    try held.put(gpa, 1, &idle);
    try held.put(gpa, 2, &stopped);
    try held.put(gpa, 3, &asked);
    try held.put(gpa, 4, &fresh);
    var out: std.ArrayList(*session.Session) = .empty;
    defer out.deinit(gpa);
    session.sweep(&held, gpa, at, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expect(out.items[0] == &idle);
    try std.testing.expectEqual(@as(u32, 3), held.count());
    try std.testing.expect(held.get(1) == null and held.get(2).? == &stopped and held.get(3).? == &asked);
}

test "claude-agent session: nothing in flight still expires after five minutes" {
    try std.testing.expectEqual(@as(?session.Reap, null), session.reapAt(at, at - 4 * min, false));
    try std.testing.expectEqual(@as(?session.Reap, null), session.reapAt(at, at - session.idle_ms, false));
    try std.testing.expectEqual(@as(?session.Reap, .idle), session.reapAt(at, at - session.idle_ms - 1, false));
    try std.testing.expectEqual(@as(?session.Reap, null), session.reapAt(at, 0, false)); // never used
    const idle = heldSession(at - 6 * min, false, &.{});
    try std.testing.expectEqual(@as(?session.Reap, .idle), session.stale(&idle, at));
    try std.testing.expectEqualStrings("restart: idle past 5 minutes", session.Reap.idle.note());
}

test "claude-agent session: a busy session whose owner is gone is reclaimed past busy_ms" {
    const gpa = std.testing.allocator;
    try std.testing.expect(session.busy_ms > session.idle_ms);
    try std.testing.expectEqual(@as(?session.Reap, null), session.reapAt(at, at - session.busy_ms, true));
    try std.testing.expectEqual(@as(?session.Reap, .busy), session.reapAt(at, at - session.busy_ms - 1, true));
    try std.testing.expectEqualStrings("restart: tool call open past 60 minutes", session.Reap.busy.note());
    // A cancelled subagent's child, its call never answered: the next sweep
    // stops it once the bound passes.
    var open = [_]session.Pending{.{ .request_id = @constCast("r1"), .rpc_id = @constCast("1"), .tool_use_id = @constCast("toolu_1") }};
    var orphan = heldSession(at - session.busy_ms - min, true, &open);
    var held: session.Held = .empty;
    defer held.deinit(gpa);
    try held.put(gpa, 7, &orphan);
    var out: std.ArrayList(*session.Session) = .empty;
    defer out.deinit(gpa);
    session.sweep(&held, gpa, at, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expect(out.items[0] == &orphan and held.count() == 0);
}

test "claude-agent session: a step that stops for graff's tool marks the session busy" {
    // The flag the rule reads is set from the step's own outcome.
    const src = @embedFile("claude_agent.zig");
    try std.testing.expect(std.mem.indexOf(u8, src, "s.awaiting = out.held_call;") != null);
    try std.testing.expect(std.mem.indexOf(u8, src, "session.stale(s, now)") != null);
}

test "claude-agent: a held call's result and a new prompt never share one delta" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The last turn ended on attempt_completion: its result sits in history,
    // never sent, and the next turn's prompt follows it.
    const ended = try parse(a,
        \\[{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"attempt_completion","input":{}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"done"}]},
        \\ {"role":"user","content":"read the next four files"}]
    );
    try std.testing.expect(history.hasPrompt(ended.array.items));
    // A steer typed during the tools still rides with the results.
    var steer = try parse(a,
        \\[{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"read_file","input":{}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"file"}]},
        \\ {"role":"user","content":"also check the tests"}]
    );
    try steer.array.items[2].object.put(a, @import("session_wake.zig").origin_key, .{ .string = @import("session_wake.zig").steer_origin });
    try std.testing.expect(!history.hasPrompt(steer.array.items));
    try std.testing.expect((try history.delta(a, steer.array.items)).?.results.len == 1);
}

test "claude-agent delta: batch images ride with a result that is not an error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One batch: an image read that worked, then a read that was refused.
    const msgs = try parse(a,
        \\[{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"read_file","input":{}},{"type":"tool_use","id":"t2","name":"read_file","input":{}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"[image: image/png]"},{"type":"tool_result","tool_use_id":"t2","content":"refused","is_error":true},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}]}]
    );
    const d = (try history.delta(a, msgs.array.items)).?;
    try std.testing.expectEqual(@as(usize, 2), d.results.len);
    try std.testing.expectEqual(@as(usize, 1), d.extra_images.len);
    try std.testing.expectEqual(@as(usize, 0), history.imageCarrier(d.results));

    // Every call failed: the last result still carries them.
    const failed = try parse(a,
        \\[{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"read_file","input":{}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"refused","is_error":true},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}]}]
    );
    const df = (try history.delta(a, failed.array.items)).?;
    try std.testing.expectEqual(@as(usize, 0), history.imageCarrier(df.results));

    // No error in the batch: unchanged, the last result carries them.
    const ok = try parse(a,
        \\[{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"read_file","input":{}},{"type":"tool_use","id":"t2","name":"read_file","input":{}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"a"},{"type":"tool_result","tool_use_id":"t2","content":"b"}]}]
    );
    const dk = (try history.delta(a, ok.array.items)).?;
    try std.testing.expectEqual(@as(usize, 1), history.imageCarrier(dk.results));
}
