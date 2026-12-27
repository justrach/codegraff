//! ACP JSON-RPC envelopes: parse, version negotiate, prompt flatten, writers.
//! Split from acp.zig so the agent loop can stream session/update without
//! growing that file past 600.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const util = @import("util.zig");
const command_catalog = @import("command_catalog.zig");

/// Highest ACP protocol version this agent implements (v1 shapes).
pub const protocol_version: i64 = 1;

pub const err_parse: i32 = -32700;
pub const err_invalid_request: i32 = -32600;
pub const err_method_not_found: i32 = -32601;
pub const err_invalid_params: i32 = -32602;
pub const err_internal: i32 = -32603;
pub const err_auth_required: i32 = -32000;
/// ACP "Resource not found": a session-scoped request named no active session.
pub const err_not_found: i32 = -32002;

/// ACP v1 `promptCapabilities` (https://agentclientprotocol.com/protocol/v1/schema).
/// Missing keys default to false; we send the three named fields so a client
/// does not have to guess. `embeddedContext` includes nested resource contents;
/// resource links are baseline ACP support, independent of this capability.
pub const PromptCapabilities = struct {
    image: bool = false,
    audio: bool = false,
    embeddedContext: bool = true,
};

/// `agentCapabilities.sessionCapabilities`: each supported method as `{}`.
/// The live CLI lists, resumes, closes and forks saves (ADR 0382,
/// acp_session_fork.zig); an embed without saves sends `{}`.
pub const SessionCapabilities = struct {
    fork: bool = false,
    list: bool = false,
    @"resume": bool = false,
    close: bool = false,

    pub fn jsonStringify(self: @This(), s: anytype) !void {
        try s.beginObject();
        inline for (.{ "fork", "list", "resume", "close" }) |name| if (@field(self, name)) {
            try s.objectField(name);
            try s.write(struct {}{});
        };
        try s.endObject();
    }
};

pub const AgentImplementation = struct {
    name: []const u8 = "graff",
    title: []const u8 = "graff",
    version: []const u8,
};

pub const AvailableCommand = struct {
    name: []const u8,
    description: []const u8,
    input: struct { hint: []const u8 },
};

pub const Request = struct {
    id: ?Value = null,
    method: []const u8 = "",
    params: ?Value = null,
};

/// Check on both the input pump and the dispatcher, before a malformed
/// request can be mistaken for a cancellation or live prompt notification.
fn validId(id: Value) bool {
    return switch (id) {
        .string => true,
        .integer => |n| n >= -9007199254740991 and n <= 9007199254740991,
        else => false,
    };
}

pub fn requestFromValue(v: Value) ?Request {
    if (v != .object) return null;
    const method = util.strFieldObj(v.object, "method") orelse return null;
    const raw_id = v.object.get("id");
    if (raw_id) |id| {
        const v2 = @import("acp_v2.zig");
        if (!validId(id) and (v2.on() or (std.mem.eql(u8, method, "initialize") and v2.negotiated(v.object.get("params")) == 2))) return null;
    }
    return .{
        .id = if (raw_id) |id| (if (id == .null) null else id) else null,
        .method = method,
        .params = v.object.get("params"),
    };
}

pub fn parseRequest(arena: Allocator, line: []const u8) ?Request {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    const v = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{ .allocate = .alloc_always }) catch return null;
    return requestFromValue(v);
}

/// One incoming line as JSON-RPC sees it (ADR 0382). A response to one of our
/// requests and a blank line need no answer; bad JSON and a value that is no
/// request object (a batch, a bare scalar, an object without `method`,
/// `result` or `error`) each get the standard error so a client is never left
/// waiting on a line graff dropped.
pub const Incoming = union(enum) {
    request: Request,
    ignore,
    parse_error,
    invalid: ?Value,
};

/// Running out of memory is not the client's parse error: it propagates.
pub fn classify(arena: Allocator, line: []const u8) error{OutOfMemory}!Incoming {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return .ignore;
    const v = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .parse_error,
    };
    if (requestFromValue(v)) |req| return .{ .request = req };
    if (v != .object) return .{ .invalid = null };
    const raw_id = v.object.get("id");
    const id: ?Value = if (raw_id) |i| switch (i) {
        .string => i,
        .integer => if (validId(i) or (!@import("acp_v2.zig").on() and util.strFieldObj(v.object, "method") == null)) i else null,
        else => null,
    } else null;
    if (v.object.get("method") == null and (v.object.contains("result") or v.object.contains("error"))) return .ignore;
    return .{ .invalid = id };
}

/// The JSON-RPC error for a line `classify` did not accept; true when it wrote one.
pub fn rejectMalformed(w: *Io.Writer, incoming: Incoming) !bool {
    switch (incoming) {
        .parse_error => try writeError(w, null, err_parse, "Parse error"),
        .invalid => |id| try writeError(w, id, err_invalid_request, "Invalid request"),
        else => return false,
    }
    return true;
}

test "classify: requests pass, responses and blanks are ignored, the rest get JSON-RPC errors" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try std.testing.expect((try classify(a, "{\"id\":1,\"method\":\"initialize\"}")) == .request);
    try std.testing.expect((try classify(a, "{\"method\":\"session/cancel\"}")) == .request);
    try std.testing.expect((try classify(a, "  \r\n")) == .ignore);
    try std.testing.expect((try classify(a, "{\"id\":\"graff-permission-1\",\"result\":{}}")) == .ignore);
    try std.testing.expect((try classify(a, "{\"id\":4,\"error\":{\"code\":-1,\"message\":\"x\"}}")) == .ignore);
    try std.testing.expect((try classify(a, "{ garbage")) == .parse_error);
    try std.testing.expect((try classify(a, "[{\"id\":1,\"method\":\"initialize\"}]")).invalid == null);
    try std.testing.expect((try classify(a, "42")).invalid == null);
    try std.testing.expectEqual(@as(i64, 9), (try classify(a, "{\"id\":9}")).invalid.?.integer);
    try std.testing.expectEqual(@as(i64, 3), (try classify(a, "{\"id\":3,\"method\":5}")).invalid.?.integer);

    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try std.testing.expect(try rejectMalformed(&w, try classify(a, "{ garbage")));
    try std.testing.expect(try rejectMalformed(&w, try classify(a, "{\"id\":\"q\"}")));
    try std.testing.expect(!try rejectMalformed(&w, try classify(a, "{\"id\":2,\"result\":{}}")));
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":\"q\",\"error\":{\"code\":-32600,\"message\":\"Invalid request\"}}\n",
        w.buffered(),
    );
}

/// The ACP error for a session-scoped request naming no active session.
pub fn writeUnknownSession(w: *Io.Writer, id: ?Value, sid: []const u8) !void {
    if (id == null) return;
    try writeErrorData(w, id, err_not_found, "Unknown session ID", .{ .sessionId = sid });
}

pub fn negotiateVersion(params: ?Value) i64 {
    // ACP requires the requested version if supported, otherwise our latest.
    // v2 is supported only behind GRAFF_ACP_V2=1 (acp_v2.zig); never echo 0.
    return @import("acp_v2.zig").negotiated(params);
}

fn blockText(block: Value) ?[]const u8 {
    if (block == .string) return block.string;
    if (block != .object) return null;
    const o = block.object;
    const kind = util.strFieldObj(o, "type") orelse "";
    if (std.mem.eql(u8, kind, "text")) return util.strFieldObj(o, "text");
    if (std.mem.eql(u8, kind, "resource_link"))
        return util.strFieldObj(o, "uri") orelse util.strFieldObj(o, "name");
    // Media blocks are the pixels/samples themselves (staged by acp_images);
    // their optional `uri` is provenance, not words the user typed.
    if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "audio")) return null;
    return util.strFieldObj(o, "text") orelse util.strFieldObj(o, "uri");
}

pub fn flattenPrompt(arena: Allocator, prompt: ?Value) ![]const u8 {
    const blocks = switch (prompt orelse return "") {
        .array => |a| a,
        .string => |s| return s,
        else => return "",
    };
    var buf: std.array_list.Managed(u8) = .init(arena);
    for (blocks.items) |block| {
        if (block == .object and std.mem.eql(u8, util.strFieldObj(block.object, "type") orelse "", "resource")) {
            const resource = block.object.get("resource") orelse continue;
            if (resource != .object) continue;
            const o = resource.object;
            const text = util.strFieldObj(o, "text");
            const blob = util.strFieldObj(o, "blob");
            if (text == null and blob == null) continue;
            if (buf.items.len != 0) try buf.append('\n');
            if (util.strFieldObj(o, "uri")) |uri| {
                try buf.appendSlice(uri);
                try buf.append('\n');
            }
            if (text) |content| {
                try buf.appendSlice(content);
            } else if (blob) |content| {
                // Preserve opaque bytes in their wire encoding, never as UTF-8.
                try buf.appendSlice("[base64");
                if (util.strFieldObj(o, "mimeType")) |mime| {
                    try buf.appendSlice(" ");
                    try buf.appendSlice(mime);
                }
                try buf.appendSlice("]\n");
                try buf.appendSlice(content);
            }
            continue;
        }
        const text = blockText(block) orelse continue;
        if (text.len == 0) continue;
        if (buf.items.len != 0) try buf.append('\n');
        try buf.appendSlice(text);
    }
    return buf.items;
}

test "flattenPrompt: an image block's uri never becomes prompt text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prompt = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"type":"text","text":"what colour is it"},
        \\ {"type":"image","data":"iVBORw0KGgo=","mimeType":"image/png","uri":"file:///tmp/shot.png"},
        \\ {"type":"audio","data":"AAAA","mimeType":"audio/wav","uri":"file:///tmp/a.wav"}]
    , .{});
    try std.testing.expectEqualStrings("what colour is it", try flattenPrompt(a, prompt));
}

test "ACP v1 rejects unsupported version claims without numeric conversion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "0", "-1", "2", "1.5", "1e100" }) |version| {
        const json = try std.fmt.allocPrint(arena.allocator(), "{{\"protocolVersion\":{s}}}", .{version});
        const value = try std.json.parseFromSliceLeaky(Value, arena.allocator(), json, .{});
        try std.testing.expectEqual(protocol_version, negotiateVersion(value));
    }
}

test "ACP embedded resources preserve URI and text alongside prompt blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"type":"text","text":"Review this"},{"type":"resource","resource":{"uri":"file:///draft.zig","mimeType":"text/plain","text":"const draft = 1;\n"}},{"type":"resource_link","uri":"file:///related.zig"}]
    , .{});
    try std.testing.expectEqualStrings("Review this\nfile:///draft.zig\nconst draft = 1;\n\nfile:///related.zig", try flattenPrompt(a, value));
}

test "ACP embedded blobs retain encoding and malformed resources are skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"type":"resource"},{"type":"resource","resource":4},{"type":"resource","resource":{"text":3}},{"type":"resource","resource":{"uri":"memory://bytes","mimeType":"application/octet-stream","blob":"AAEC"}}]
    , .{});
    try std.testing.expectEqualStrings("memory://bytes\n[base64 application/octet-stream]\nAAEC", try flattenPrompt(a, value));
}

pub fn writeResult(w: *Io.Writer, id: ?Value, result: anytype) !void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    try s.objectField("id");
    try s.write(id);
    try s.objectField("result");
    try s.write(result);
    try s.endObject();
    try w.writeByte('\n');
}

pub fn writeError(w: *Io.Writer, id: ?Value, code: i32, message: []const u8) !void {
    return writeErrorData(w, id, code, message, null);
}

pub fn writeErrorData(w: *Io.Writer, id: ?Value, code: i32, message: []const u8, data: anytype) !void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    try s.objectField("id");
    try s.write(id);
    try s.objectField("error");
    try s.beginObject();
    try s.objectField("code");
    try s.write(code);
    try s.objectField("message");
    try s.write(message);
    if (@TypeOf(data) != @TypeOf(null)) {
        try s.objectField("data");
        try s.write(data);
    }
    try s.endObject();
    try s.endObject();
    try w.writeByte('\n');
}

pub fn writeNotification(w: *Io.Writer, method: []const u8, params: anytype) !void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.write(.{ .jsonrpc = "2.0", .method = method, .params = params });
    try w.writeByte('\n');
}

/// One `agent_message_chunk` notification (the v0 final-text update).
/// Provider citation markers are removed on the way out (acp_citations.zig).
pub fn writeSessionUpdate(w: *Io.Writer, session_id: []const u8, raw: []const u8) !void {
    _ = try writeSessionUpdateVisible(w, session_id, raw);
}

/// Like `writeSessionUpdate`, returning whether non-whitespace visible text
/// remained after stripping citation markers. Callers use this so whitespace-
/// only or citation-only chunks never suppress a turn's `final` answer.
pub fn writeSessionUpdateVisible(w: *Io.Writer, session_id: []const u8, raw: []const u8) !bool {
    const cleaned = @import("acp_citations.zig").filter(session_id, .message, raw);
    defer cleaned.deinit();
    const text = cleaned.text;
    if (text.len == 0 and raw.len != 0) return false; // the chunk was all marker
    const visible = std.mem.trim(u8, text, " \t\r\n").len != 0;
    const v2 = @import("acp_v2.zig");
    if (v2.on()) {
        try v2.writeChunk(w, session_id, false, text);
        return visible;
    }
    try writeNotification(w, "session/update", .{
        .sessionId = session_id,
        .update = .{
            .sessionUpdate = "agent_message_chunk",
            .content = .{ .type = "text", .text = text },
        },
    });
    return visible;
}

/// ACP v1 slash-command advertisement (`available_commands_update`).
pub fn writeAvailableCommands(w: *Io.Writer, session_id: []const u8, commands: []const AvailableCommand) !void {
    try writeNotification(w, "session/update", .{
        .sessionId = session_id,
        .update = .{
            .sessionUpdate = "available_commands_update",
            .availableCommands = commands,
        },
    });
}

/// The advertised set shares the REPL catalog, except for terminal-only
/// controls. Names go out bare: ACP owns the leading slash.
pub fn slashCommands() []const AvailableCommand {
    const built = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [command_catalog.commands.len]AvailableCommand = undefined;
        var n: usize = 0;
        for (command_catalog.commands) |c| {
            // ACP checkpoints use lifecycle admission, graff/status and graff/discard.
            if (std.mem.eql(u8, c.name, "/checkpoint")) continue;
            out[n] = .{
                .name = c.name[1..],
                .description = c.desc,
                .input = .{ .hint = argumentHint(c.name, c.usage) },
            };
            n += 1;
        }
        const frozen = out[0..n].*;
        break :blk frozen;
    };
    return &built;
}

/// ACP's `input.hint` is shown after the command the user already typed, so
/// it carries only the arguments: `/swarm [-n N] <goal>` hints `[-n N] <goal>`.
fn argumentHint(name: []const u8, usage: []const u8) []const u8 {
    if (usage.len < name.len or !std.mem.eql(u8, usage[0..name.len], name)) return usage;
    return std.mem.trimStart(u8, usage[name.len..], " ");
}

test "advertised commands hint only their arguments, /swarm included" {
    var swarm: ?AvailableCommand = null;
    for (slashCommands()) |c| {
        try std.testing.expect(!std.mem.startsWith(u8, c.input.hint, "/"));
        try std.testing.expect(!std.mem.eql(u8, c.name, "checkpoint"));
        if (std.mem.eql(u8, c.name, "swarm")) swarm = c;
    }
    try std.testing.expectEqualStrings("[-n N] <goal>", swarm.?.input.hint);
    try std.testing.expectEqualStrings("[models]", argumentHint("/refresh", "/refresh [models]"));
    try std.testing.expectEqualStrings("", argumentHint("/clear", ""));
}

test "EventSink: whitespace-only and citation-only text chunks do not set saw_text" {
    const stream = @import("acp_stream.zig");
    var output: Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var session_id: []const u8 = "saw-text-visible";
    defer @import("acp_citations.zig").endTurn(session_id);
    var saw = false;
    var sink: stream.EventSink = undefined;
    sink.init(std.testing.allocator, &output.writer, &session_id, &saw);
    defer sink.deinit();

    // Whitespace-only or citation-only chunks after tool work must not flip
    // saw_text to true, or acp_live_turn suppresses the turn's final answer.
    try sink.writer.writeAll("{\"type\":\"text\",\"text\":\"\\n  \\t\"}\n");
    try sink.writer.writeAll("{\"type\":\"text\",\"text\":\"\\ue200cite\\ue202turn0search0\\ue201\"}\n");
    try sink.writer.flush();
    try std.testing.expect(!saw);

    // Visible text latches saw_text; trailing whitespace after it keeps saw_text true.
    try sink.writer.writeAll("{\"type\":\"text\",\"text\":\"Actual reply\"}\n");
    try sink.writer.writeAll("{\"type\":\"text\",\"text\":\"\\n\"}\n");
    try sink.writer.flush();
    try std.testing.expect(saw);
}
