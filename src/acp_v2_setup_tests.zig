const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const engine = @import("acp_engine.zig");
const proto = @import("acp_protocol.zig");
const setup = @import("acp_v2_setup.zig");
const v2 = @import("acp_v2.zig");

const initialize = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":2,\"info\":{\"name\":\"test\",\"version\":\"1\"}}}";
const create = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}";

const Fixture = struct {
    level: []const u8 = "low",
    model: []const u8 = "first",
    attached: usize = 0,
    empty: bool = false,

    fn turn(_: *anyopaque, _: Allocator, _: []const u8) anyerror![]const u8 {
        return "fixture reply";
    }
    fn config(ctx: *anyopaque, _: Allocator) anyerror!?engine.ConfigOption {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        return .{ .currentValue = f.level, .options = if (f.empty) &.{} else &.{ .{ .value = "low", .name = "Low" }, .{ .value = "high", .name = "High" } } };
    }
    fn speed(_: *anyopaque, _: Allocator) anyerror!?engine.ConfigOption {
        return .{ .id = "serviceTier", .name = "Service Tier", .category = "speed", .currentValue = "fast", .options = &.{.{ .value = "fast", .name = "Fast" }} };
    }
    fn modelOption(ctx: *anyopaque, _: Allocator) anyerror!?engine.ConfigOption {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        return .{ .id = "model", .name = "Model", .category = "model", .currentValue = f.model, .options = &.{ .{ .value = "first", .name = "First" }, .{ .value = "second", .name = "Second" } } };
    }
    fn set(ctx: *anyopaque, value: []const u8) anyerror!bool {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, value, "high")) return false;
        f.level = "high";
        return true;
    }
    fn setModel(ctx: *anyopaque, value: []const u8) anyerror!bool {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, value, "second")) return false;
        f.model = "second";
        return true;
    }
    fn attach(ctx: *anyopaque, _: Allocator, _: ?Value) anyerror!void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.attached += 1;
    }
};

fn send(d: *engine.Dispatch, a: Allocator, line: []const u8) !Value {
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try engine.handleLine(d, a, &out.writer, line);
    // Parse the entire output: an extra legacy notification is a failure.
    return std.json.parseFromSliceLeaky(Value, a, out.written(), .{ .allocate = .alloc_always });
}

fn errorCode(response: Value) i64 {
    return response.object.get("error").?.object.get("code").?.integer;
}

fn option(result: Value, i: usize) std.json.ObjectMap {
    return result.object.get("result").?.object.get("configOptions").?.array.items[i].object;
}

test "ACP November setup keeps all selectors and commands on the typed new and update wires" {
    defer v2.resetForTest();
    v2.gate = true;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = .{};
    var d: engine.Dispatch = .{ .turn = Fixture.turn, .ctx = &f, .durable_session_id = "fixture", .config = Fixture.config, .set_config = Fixture.set, .service_tier_config = Fixture.speed };
    _ = try send(&d, a, initialize);
    const before = try engine.configOptions(&d, a);
    const response = try send(&d, a, create);
    const result = response.object.get("result").?.object;
    try std.testing.expectEqualStrings("fixture", result.get("sessionId").?.string);
    const options = result.get("configOptions").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), options.len);
    try std.testing.expectEqualStrings("thought_level", options[0].object.get("configId").?.string);
    try std.testing.expect(!options[0].object.contains("id"));
    try std.testing.expectEqualStrings("select", options[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("low", options[0].object.get("currentValue").?.string);
    try std.testing.expectEqual(@as(usize, 2), options[0].object.get("options").?.array.items.len);
    try std.testing.expectEqualStrings("_speed", options[1].object.get("category").?.string);
    const commands = result.get("availableCommands").?.array.items;
    try std.testing.expectEqual(proto.slashCommands().len, commands.len);
    for (commands, proto.slashCommands()) |wire, source| {
        try std.testing.expectEqualStrings("command", wire.object.get("type").?.string);
        try std.testing.expectEqualStrings(source.name, wire.object.get("name").?.string);
        try std.testing.expectEqualStrings(source.description, wire.object.get("description").?.string);
        const input = wire.object.get("input").?.object;
        try std.testing.expectEqualStrings("text", input.get("type").?.string);
        try std.testing.expectEqualStrings(source.input.hint, input.get("hint").?.string);
    }
    const base = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/set_config_option\",\"params\":{\"sessionId\":\"fixture\",\"configId\":\"thought_level\",\"value\":\"high\"";
    try std.testing.expectEqual(@as(i64, -32602), errorCode(try send(&d, a, base ++ "}}")));
    try std.testing.expectEqualStrings("low", f.level);
    try std.testing.expectEqual(@as(i64, -32602), errorCode(try send(&d, a, base ++ ",\"type\":\"boolean\"}}")));
    const changed = try send(&d, a, base ++ ",\"type\":\"id\"}}");
    try std.testing.expectEqualStrings("high", option(changed, 0).get("currentValue").?.string);
    try std.testing.expectEqualStrings("thought_level", option(changed, 0).get("configId").?.string);
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try engine.emitConfigChange(&d, a, &out.writer, "fixture", before);
    const notify = try std.json.parseFromSliceLeaky(Value, a, out.written(), .{});
    const update = notify.object.get("params").?.object.get("update").?.object;
    try std.testing.expectEqualStrings("config_option_update", update.get("sessionUpdate").?.string);
    try std.testing.expectEqualStrings("thought_level", update.get("configOptions").?.array.items[0].object.get("configId").?.string);
}

test "ACP November setup validates before attaching and never hides an invalid option" {
    defer v2.resetForTest();
    v2.gate = true;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = .{};
    var d: engine.Dispatch = .{ .turn = Fixture.turn, .ctx = &f, .config = Fixture.config, .mcp_servers = Fixture.attach };
    _ = try send(&d, a, initialize);
    for ([_][]const u8{
        "{\"cwd\":\"relative\"}",
        "{\"cwd\":\"/tmp\",\"systemPrompt\":{}}",
        "{\"cwd\":\"/tmp\",\"additionalDirectories\":[\"/tmp/other\"]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"m\",\"command\":\"/tmp/m\"}]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"stdio\",\"name\":\"m\",\"command\":\"relative\"}]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"stdio\",\"name\":\"m\",\"command\":\"/tmp/m\"},{\"type\":\"stdio\",\"name\":\"m\",\"command\":\"/tmp/m\"}]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"m\",\"url\":\"https://example.invalid\",\"headers\":[3]}]}",
    }) |params| {
        const line = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{s}}}", .{params});
        try std.testing.expectEqual(@as(i64, -32602), errorCode(try send(&d, a, line)));
        try std.testing.expectEqual(@as(usize, 0), f.attached);
        try std.testing.expect(d.session_id == null);
    }
    f.empty = true;
    const bad = try send(&d, a, create);
    try std.testing.expectEqual(@as(i64, -32603), errorCode(bad));
    try std.testing.expect(d.session_id == null);
    f.empty = false;
    const valid = try send(&d, a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"stdio\",\"name\":\"m\",\"command\":\"/tmp/m\"}]}}");
    try std.testing.expect(valid.object.contains("result"));
    try std.testing.expectEqual(@as(usize, 1), f.attached);
}

test "ACP November setup handles a model-only setter and typed resume result" {
    defer v2.resetForTest();
    v2.gate = true;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = .{};
    var d: engine.Dispatch = .{ .turn = Fixture.turn, .ctx = &f, .model_config = Fixture.modelOption, .set_model = Fixture.setModel };
    _ = try send(&d, a, initialize);
    _ = try send(&d, a, create);
    const line = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/set_config_option\",\"params\":{\"sessionId\":\"acp-0-1\",\"configId\":\"model\",\"type\":\"id\",\"value\":\"second\"}}";
    const changed = try send(&d, a, line);
    try std.testing.expectEqualStrings("second", option(changed, 0).get("currentValue").?.string);
    const req = proto.parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/resume\"}").?;
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try setup.writeResumeResult(&out.writer, req, try engine.configOptions(&d, a), proto.slashCommands(), .{ .fixture = true });
    const resumed = try std.json.parseFromSliceLeaky(Value, a, out.written(), .{});
    try std.testing.expectEqualStrings("model", option(resumed, 0).get("configId").?.string);
    const body = resumed.object.get("result").?.object;
    try std.testing.expectEqual(proto.slashCommands().len, body.get("availableCommands").?.array.items.len);
    try std.testing.expect(body.get("_meta").?.object.get("fixture").?.bool);
}
