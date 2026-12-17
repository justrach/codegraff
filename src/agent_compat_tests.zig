//! Feed provider-shaped turns through native dispatch and serialize the next
//! request. No login, provider requests, provider-specific tools or network.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const providers = @import("provider.zig");
const Provider = providers.Provider;
const messages = @import("messages.zig");
const repeated = @import("compact_repeated_reads.zig");
const wake = @import("session_wake.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

fn fixture(a: Allocator, id: []const u8) Agent {
    const keys: providers.Keys = .{ .values = @splat(null) };
    const spec = providers.specFor(id).?;
    return .{
        .gpa = a,
        .arena = a,
        .io = std.testing.io,
        .client = undefined,
        .provider = keys.build(spec, "fixture", spec.default_model),
        .messages = .init(a),
        .session_name = "", // Never queue asynchronous writes from a test arena.
        .sub = false,
        .label = "fixture",
        .out = null,
    };
}

fn step(agent: *Agent, id: []const u8, name: []const u8, args: anytype) !void {
    return stepWire(agent, id, name, args, false);
}

fn stepWire(agent: *Agent, id: []const u8, name: []const u8, args: anytype, wrong_type: bool) !void {
    const a = agent.arena;
    const json = std.json.Stringify.valueAlloc;
    const raw = switch (agent.provider.kind) {
        .openai => try json(a, .{ .choices = .{.{ .message = .{ .role = "assistant", .content = null, .tool_calls = .{.{ .id = id, .type = "function", .function = .{ .name = name, .arguments = try json(a, args, .{}) } }} }, .finish_reason = "tool_calls" }} }, .{}),
        .anthropic => try json(a, .{ .role = "assistant", .stop_reason = "tool_use", .content = .{.{ .type = "tool_use", .id = id, .name = name, .input = args }} }, .{}),
        .responses => try json(a, .{ .output = .{.{ .type = "function_call", .call_id = id, .name = name, .arguments = try json(a, args, .{}) }} }, .{}),
        .interactions => try json(a, .{ .steps = .{.{ .type = "function_call", .id = id, .name = name, .arguments = args }} }, .{}),
    };
    const input = (try std.json.parseFromSliceLeaky(Value, a, raw, .{})).object;
    if (wrong_type) {
        const target = switch (agent.provider.kind) {
            .openai => &input.get("choices").?.array.items[0].object.get("message").?.object.get("tool_calls").?.array.items[0].object.getPtr("function").?.object,
            .anthropic => &input.get("content").?.array.items[0].object,
            .responses => &input.get("output").?.array.items[0].object,
            .interactions => &input.get("steps").?.array.items[0].object,
        };
        target.getPtr(if (agent.provider.kind == .anthropic) "input" else "arguments").?.* = .{ .integer = 987654321 };
    }
    const final = try @import("agent_steps.zig").stepForWire(agent, input);
    try expect(final == null);
}

fn request(agent: *Agent) ![]const u8 {
    const body = try agent.buildBody(null, false, false, false);
    try expect(std.mem.indexOf(u8, body, wake.origin_key) == null);
    _ = try std.json.parseFromSliceLeaky(Value, agent.arena, body, .{});
    return body;
}

const routes = [_][]const u8{ "xai", "openai", "anthropic", "claude-agent", "google", "deepseek", "xai" };

test "agent compatibility: reject wrong argument types and accept a corrected call across wires" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "safe.txt", .data = "corrected-read-ok" });
    const saved = providers.g_xai_responses;
    defer providers.g_xai_responses = saved;
    for (routes, 0..) |id, i| {
        providers.g_xai_responses = i == 0;
        errdefer std.debug.print("Failed recovery: {s} ({d})\n", .{ id, i });
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var agent = fixture(a, id);
        agent.agent_cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
        try agent.messages.append(try messages.textMessage(a, "user", "Read safe.txt"));
        @import("history_wire.zig").prepare(a, agent.provider.kind, &agent.messages);
        try stepWire(&agent, "bad", "read_file", .{}, true);
        const refused = try request(&agent);
        try expect(std.mem.indexOf(u8, refused, "the call was not executed") != null);
        try expect(std.mem.indexOf(u8, refused, "987654321") == null);
        try equal(1, agent.health.snapshot.failures);
        try step(&agent, "good", "read_file", .{ .path = "safe.txt" });
        const fixed = try request(&agent);
        try expect(std.mem.indexOf(u8, fixed, "corrected-read-ok") != null);
        try equal(1, agent.health.snapshot.failures);
        agent.output_schema = "{\"type\":\"object\",\"properties\":{\"portable_key\":{\"type\":\"string\"}}}";
        try expect(std.mem.indexOf(u8, try request(&agent), "portable_key") != null);
    }
}

test "credit usage: keep a separate settlement chunk through chat and messages assembly" {
    const receipt = "data: {\"codegraff_billing\":{\"settled\":true,\"currency\":\"USD\",\"charge_micro_usd\":42}}\n";
    const chat = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1}}\n" ++ receipt ++ "data: [DONE]\n";
    const msg = "data: {\"type\":\"message_start\",\"message\":{\"role\":\"assistant\",\"usage\":{\"input_tokens\":10}}}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n" ++ receipt;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var agent = fixture(arena.allocator(), "codegraff");
    for ([_][]const u8{ chat, msg }, 0..) |wire, i| {
        agent.provider.kind = if (i == 0) .openai else .anthropic;
        const root = (try agent.assembleStream(wire)).?;
        try equal(@as(?u64, 42), @import("pricing_gateway.zig").settledCharge(.{ .object = root }));
    }
}

test "agent compatibility: malformed streaming fragments cannot become completed no-argument calls" {
    const chat =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"bad","function":{"name":"todo_read","arguments":[]}}]},"finish_reason":"tool_calls"}]}
    ;
    const interactions =
        \\data: {"index":0,"step":{"id":"bad","name":"todo_read","type":"function_call"}}
        \\data: {"index":0,"delta":{"type":"arguments_delta","arguments":"{\"fragment\":"}}
        \\data: {"interaction":{"status":"completed"}}
    ;
    for ([_][]const u8{ "google", "deepseek" }) |id| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var agent = fixture(a, id);
        try agent.messages.append(try messages.textMessage(a, "user", "Inspect the checklist"));
        @import("history_wire.zig").prepare(a, agent.provider.kind, &agent.messages);
        const steps = @import("agent_steps.zig");
        const wire = if (agent.provider.kind == .interactions) interactions else chat;
        const root = (try steps.assembleStream(&agent, wire)).?;
        try expect(try steps.stepForWire(&agent, root) == null);
        const body = try request(&agent);
        try expect(std.mem.indexOf(u8, body, "the call was not executed") != null);
        try expect(std.mem.indexOf(u8, body, "fragment") == null);
    }
}

test "agent compatibility: Responses drops only explicitly rejected options, once per option" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const adapt = @import("route_compat.zig").adaptResponses;
    const Failure = @import("agent_responses.zig").ResponsesFailure;
    const tools = "[{\"type\":\"function\",\"name\":\"read_file\",\"parameters\":{\"type\":\"object\"}}]";
    var agent = fixture(a, "openai");
    const initial = try agent.buildBody(tools, true, true, true);
    try expect(std.mem.indexOf(u8, initial, "\"parallel_tool_calls\":true") != null);
    var failure = Failure{ .http_status = 400, .message = "Unsupported parameter: 'parallel_tool_calls'", .code = "unsupported_parameter" };
    try expect(!adapt(&agent, failure, null));
    try expect(!adapt(&agent, .{ .message = "Invalid value for parallel_tool_calls" }, tools));
    try expect(!adapt(&agent, .{ .message = "Unsupported parameter: 'reasoning.summary'" }, tools));
    failure.http_status = 403;
    try expect(!adapt(&agent, failure, tools));
    failure.http_status = 400;
    try expect(adapt(&agent, failure, tools));
    try expect(!adapt(&agent, failure, tools));
    const retry = try agent.buildBody(tools, true, true, true);
    try expect(std.mem.indexOf(u8, retry, "parallel_tool_calls") == null);
    try expect(std.mem.indexOf(u8, retry, "\"reasoning\":") != null);
    failure.message = "Unsupported parameter: 'reasoning.effort'";
    try expect(adapt(&agent, failure, tools));
    try expect(!adapt(&agent, failure, tools));
    const final = try agent.buildBody(tools, true, true, true);
    try expect(std.mem.indexOf(u8, final, "\"reasoning\":") == null);
    try expect(std.mem.indexOf(u8, final, "\"tool_choice\":\"required\"") != null);
    try expect(std.mem.indexOf(u8, final, "read_file") != null);
}

test "agent compatibility: same read, failed check and withheld completion on all native wires" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = &@import("util.zig").repeatBytes("compat-window-abc", 192);
    try tmp.dir.writeFile(io, .{ .sub_path = "source.txt", .data = bytes });
    const saved = providers.g_xai_responses;
    defer providers.g_xai_responses = saved;
    for (routes, 0..) |id, index| {
        providers.g_xai_responses = index == 0; // Both Grok transports.
        errdefer std.debug.print("Failed route: {s} ({d})\n", .{ id, index });
        // Each route starts a fresh run. An exploration nudge changes the
        // result bytes and must never count as an identical read.
        @import("tool_balance.zig").reset();
        defer @import("tool_balance.zig").reset();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var agent = fixture(a, id);
        const kind = agent.provider.kind;
        agent.agent_cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
        const path = "source.txt";
        try agent.messages.append(try messages.textMessage(a, "user", "Check the source"));
        @import("history_wire.zig").prepare(a, kind, &agent.messages);
        for (0..3) |i| try step(&agent, try std.fmt.allocPrint(a, "read-{d}", .{i}), "read_file", .{ .path = path });
        const read_body = try request(&agent);
        try expect(std.mem.indexOf(u8, read_body, bytes) != null);
        try expect(std.mem.indexOf(u8, read_body, "read-2") != null);
        try equal(0, agent.health.snapshot.failures);
        var copies = try repeated.olderCopies(a, agent.messages.items, agent.messages.items.len - 1, 4096);
        defer copies.deinit(a);
        try equal(2, copies.items.len);
        for (copies.items) |slot| try std.testing.expectEqualStrings(bytes, slot.string);
        agent.eval_cmd = "not executed";
        try step(&agent, "finish-id", "attempt_completion", .{ .result = "done" });
        const body = try request(&agent);
        try expect(std.mem.indexOf(u8, body, "completion blocked") != null);
        try expect(std.mem.indexOf(u8, body, if (kind == .anthropic) "\"is_error\":true" else "[error]") != null);
        if (std.mem.eql(u8, id, "claude-agent")) {
            const last = agent.messages.items[agent.messages.items.len - 1];
            const block = last.object.get("content").?.array.items[0];
            const mcp = try @import("claude_agent_wire.zig").toolResult(a, block.object, "", &.{});
            try expect(std.mem.indexOf(u8, mcp, "\"isError\":true") != null);
            try expect(std.mem.indexOf(u8, mcp, "completion blocked") != null);
        }
        try equal(1, agent.health.snapshot.failures);
        try expect(agent.completed == null and !agent.eval_verified);
    }
}

test "agent compatibility: legacy, cancelled, pending, failed and unstarted results never supply a small-read receipt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = &@import("util.zig").repeatBytes("x", 3072);
    const args = (try std.json.parseFromSliceLeaky(Value, a, "{\"path\":\"a\"}", .{}));
    inline for (.{ Provider.Kind.responses, Provider.Kind.interactions }) |kind| {
        var history = std.json.Array.init(a);
        for (0..9) |i| {
            const cid = try std.fmt.allocPrint(a, "r-{d}", .{i});
            const call = try std.json.Stringify.valueAlloc(a, .{ .type = "function_call", .name = "read_file", .id = cid, .arguments = args }, .{});
            try history.append(try std.json.parseFromSliceLeaky(Value, a, call, .{}));
            var item = try @import("agent_steps.zig").functionOutcome(a, kind, .{ .name = "read_file", .id = cid, .input = args }, .{
                .text = bytes,
                .is_error = i == 0,
                .pending = i == 1,
                .not_started = i == 2,
                .cancelled = i == 3,
            });
            if (i >= 4) _ = item.object.orderedRemove(wake.origin_key);
            try expect(!item.object.contains(wake.origin_key));
            try history.append(item);
        }
        var older = try repeated.olderCopies(a, history.items, history.items.len, 4096);
        defer older.deinit(a);
        try equal(0, older.items.len);
    }
}
