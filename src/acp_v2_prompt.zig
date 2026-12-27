//! ACP v2 `session/prompt`: acceptance means insertion. The request is
//! answered with the user message's `messageId` before the turn runs; the
//! turn's outcome travels as `state_update` (running → idle + stopReason).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const engine = @import("acp_engine.zig");
const proto = @import("acp_protocol.zig");
const acp_workspace = @import("acp_workspace.zig");
const util = @import("util.zig");
const v2 = @import("acp_v2.zig");

pub fn invalid(params: ?std.json.Value, images: bool) ?[]const u8 {
    const p = params orelse return "Missing prompt";
    if (p != .object) return "Invalid prompt";
    if (p.object.get("idempotencyKey")) |key| if (key != .null) {
        if (key != .string or key.string.len == 0 or key.string.len > 4 * 255 or
            (std.unicode.utf8CountCodepoints(key.string) catch return "Invalid idempotencyKey") > 255) return "Invalid idempotencyKey";
        // The optional recovery extension has its own admission and retry contract.
        if (p.object.contains("clientUserMessageId") or p.object.contains("expectedTurnId") or p.object.contains("resumeFromTurnId"))
            return "Use either idempotencyKey or the Graff receipt extension";
    };
    const prompt = p.object.get("prompt") orelse return "Missing prompt";
    if (prompt == .string) return null; // legacy embedded callers
    if (prompt != .array) return "Invalid prompt";
    for (prompt.array.items) |item| {
        if (item != .object) return "Invalid prompt content";
        const typ = util.strFieldObj(item.object, "type") orelse return "Missing prompt content type";
        if (std.mem.eql(u8, typ, "text") or std.mem.eql(u8, typ, "resource") or std.mem.eql(u8, typ, "resource_link") or
            (images and std.mem.eql(u8, typ, "image"))) continue;
        return "Unsupported prompt content type";
    }
    return null;
}

pub fn keyDigest(sid: []const u8, key: []const u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(sid);
    h.update("\x00");
    h.update(key);
    return h.finalResult();
}

pub fn keyedId(digest: [32]u8) [73]u8 {
    return "msg_user_".* ++ std.fmt.bytesToHex(digest, .lower);
}

pub const Insertion = union(enum) { inserted: Io.File, prior: []const u8 };

pub fn promptTurn(d: *engine.Dispatch, arena: Allocator, w: *Io.Writer, req: proto.Request) !void {
    d.commands = @import("acp_command_intent.zig").selected(req.params);
    const obj: ?std.json.ObjectMap = if (req.params) |p| (if (p == .object) p.object else null) else null;
    const sid = blk: {
        if (obj) |o| if (util.strFieldObj(o, "sessionId")) |s| break :blk s;
        break :blk d.session_id orelse "";
    };
    const prompt = if (obj) |o| o.get("prompt") else null;
    if (d.bind_session) |bind| bind(d.ctx, sid);
    // Everything that can reject the prompt happens before insertion, where a
    // JSON-RPC error is still the right answer.
    const config_before = engine.configOptions(d, arena) catch |err|
        return engine.respondError(w, req, proto.err_internal, @errorName(err));
    acp_workspace.snapshot(d.workspace);
    // Before slash handling: an agent's room line must not run as a command.
    const text = try @import("acp_room.zig").frame(arena, req.params, try proto.flattenPrompt(arena, prompt));
    var id_buf: [48]u8 = undefined;
    var keyed_buf: [73]u8 = undefined;
    var receipt: ?Io.File = null;
    defer if (receipt) |file| file.close(d.workspace.?.io);
    defer d.active_key = null;
    const key_field = if (obj) |o| util.strFieldObj(o, "idempotencyKey") else null;
    const message_id = if (key_field) |key| blk: {
        const claim = d.claim_prompt orelse return engine.respondError(w, req, proto.err_invalid_params, "No session receipt store");
        const digest = keyDigest(sid, key);
        keyed_buf = keyedId(digest);
        const env = d.workspace orelse return engine.respondError(w, req, proto.err_internal, "No session workspace");
        const inserted = claim(env.io, sid, digest) catch |err|
            return engine.respondError(w, req, proto.err_internal, @errorName(err));
        switch (inserted) {
            .inserted => |file| receipt = file,
            .prior => |reason| {
                if (req.id != null) try proto.writeResult(w, req.id, .{
                    .messageId = &keyed_buf,
                    ._meta = .{ .@"graff/turnOutcome" = .{ .stopReason = reason } },
                });
                return;
            },
        }
        d.active_key = digest;
        break :blk keyed_buf[0..];
    } else d.admitted_id orelse v2.mint(&id_buf, "user");
    if (req.id != null) try proto.writeResult(w, req.id, .{ .messageId = message_id });
    try v2.writeUserMessage(w, sid, message_id, prompt, text);
    try v2.writeRunning(w, sid);
    try w.flush();

    const outcome = run(d, arena, w, sid, text, prompt);
    // A retry has no new turn to drive an idle update. Keep only its stop
    // reason, not the prompt or diagnostics. A torn record is never success.
    if (receipt) |file| {
        const reason = switch (outcome) {
            .stop => |stop| stop,
            .failed => "error",
        };
        file.writeStreamingAll(d.workspace.?.io, reason) catch {};
    }
    engine.emitConfigChange(d, arena, w, sid, config_before) catch {};
    acp_workspace.emitChange(d.workspace, arena, w, sid) catch {};
    try engine.emitMeter(d, w, sid);
    switch (outcome) {
        .stop => |stop| try v2.writeIdle(w, sid, stop),
        .failed => |failed| try v2.writeFailedDetail(w, sid, failed.message, failed.recovery, failed.detail),
    }
}

const Outcome = union(enum) {
    stop: []const u8,
    failed: struct {
        message: []const u8,
        recovery: ?@import("auth_recovery.zig").Recovery,
        detail: ?@import("provider_error_copy.zig").Detail = null,
    },
};

fn run(d: *engine.Dispatch, arena: Allocator, w: *Io.Writer, sid: []const u8, text: []const u8, prompt: ?std.json.Value) Outcome {
    @import("acp_citations.zig").endTurn(sid); // a failed turn must not leave a marker open
    if (if (d.commands) d.slash else null) |slash| {
        const reply = slash(d.ctx, arena, text) catch |err| return failure(d, err);
        if (reply) |plain| {
            if (plain.len > 0) proto.writeSessionUpdate(w, sid, plain) catch |err| return failure(d, err);
            return .{ .stop = "end_turn" };
        }
    }
    if (d.after_user) |after| after(d.ctx, arena, text, prompt);
    const final = d.turn(d.ctx, arena, text) catch |err| return failure(d, err);
    if (final.len > 0) proto.writeSessionUpdate(w, sid, final) catch |err| return failure(d, err);
    const extra = if (engine.extra_cancelled) |f| f() else false;
    return .{ .stop = if (engine.cancel_flag.load(.acquire) or extra) "cancelled" else "end_turn" };
}

fn failure(d: *engine.Dispatch, err: anyerror) Outcome {
    if (err == error.Interrupted or err == error.Canceled) return .{ .stop = "cancelled" };
    if (err == error.RunBudgetExhausted) return .{ .stop = "max_turn_requests" };
    return .{ .failed = .{
        .message = if (d.error_message) |message| message(d.ctx, err) else @errorName(err),
        .recovery = if (d.error_recovery) |recover| recover(d.ctx, err) else null,
        .detail = if (d.error_detail) |det| det(d.ctx, err) else null,
    } };
}

fn echoTurn(_: *anyopaque, arena: Allocator, text: []const u8) anyerror![]const u8 {
    return std.fmt.allocPrint(arena, "echo:{s}", .{text});
}

fn v2Session(d: *engine.Dispatch, a: Allocator, w: *Io.Writer) !void {
    v2.gate = true;
    try engine.handleLine(d, a, w, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":2,\"capabilities\":{},\"info\":{\"name\":\"t\",\"version\":\"1\"}}}");
    try engine.handleLine(d, a, w, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
}

test "v2 prompt: messageId ack, user_message, running, chunks, idle end_turn" {
    defer v2.resetForTest();
    const was = engine.cancel_flag.swap(false, .acq_rel);
    defer engine.cancel_flag.store(was, .release);
    const extra = engine.extra_cancelled;
    engine.extra_cancelled = null;
    defer engine.extra_cancelled = extra;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var d: engine.Dispatch = .{ .turn = echoTurn, .ctx = undefined };
    try v2Session(&d, a, &out.writer);
    const init = out.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, init, "\"protocolVersion\":2,\"capabilities\"") != null);
    try std.testing.expect(v2.on());
    out.clearRetainingCapacity();
    try engine.handleLine(&d, a, &out.writer, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"acp-0-1\",\"prompt\":[{\"type\":\"text\",\"text\":\"ping\"}]}}");
    const bytes = out.writer.buffered();
    const ack = std.mem.indexOf(u8, bytes, "\"id\":3,\"result\":{\"messageId\":\"msg_user_") orelse return error.MissingAck;
    const user = std.mem.indexOf(u8, bytes, "\"sessionUpdate\":\"user_message\"") orelse return error.MissingUserMessage;
    const running = std.mem.indexOf(u8, bytes, "\"state\":\"running\"") orelse return error.MissingRunning;
    const chunk = std.mem.indexOf(u8, bytes, "\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":\"msg_agent_") orelse return error.MissingChunk;
    const idle = std.mem.indexOf(u8, bytes, "\"state\":\"idle\",\"stopReason\":\"end_turn\"") orelse return error.MissingIdle;
    try std.testing.expect(ack < user and user < running and running < chunk and chunk < idle);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"text\":\"echo:ping\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "stopReason\":\"end_turn\"}}") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"id\":3"));
}

test "v2 prompt: an accepted turn fails on the idle update, not in a second response" {
    defer v2.resetForTest();
    const Failing = struct {
        fn turn(_: *anyopaque, _: Allocator, _: []const u8) anyerror![]const u8 {
            return error.ApiError;
        }
    };
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var d: engine.Dispatch = .{ .turn = Failing.turn, .ctx = undefined };
    try v2Session(&d, a, &out.writer);
    out.clearRetainingCapacity();
    try engine.handleLine(&d, a, &out.writer, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"acp-0-1\",\"prompt\":\"x\"}}");
    const bytes = out.writer.buffered();
    const ack = std.mem.indexOf(u8, bytes, "\"id\":4,\"result\":{\"messageId\":\"msg_user_") orelse return error.MissingAck;
    const running = std.mem.indexOf(u8, bytes, "\"state\":\"running\"") orelse return error.MissingRunning;
    const idle = std.mem.indexOf(u8, bytes, "\"sessionUpdate\":\"state_update\",\"state\":\"idle\",\"stopReason\":\"error\"") orelse return error.MissingIdle;
    try std.testing.expect(ack < running and running < idle);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"id\":4"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"state\":\"idle\""));
    try std.testing.expect(std.mem.indexOf(u8, bytes[idle..], "\"error\":{\"code\":-32603,\"message\":\"ApiError\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes[idle..], "\"_meta\":{\"graff/error\":\"ApiError\"}") != null);
}

test "v1 prompt shape is untouched when the gate is closed" {
    defer v2.resetForTest();
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var d: engine.Dispatch = .{ .turn = echoTurn, .ctx = undefined };
    v2.gate = false;
    try engine.handleLine(&d, a, &out.writer, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":2}}");
    try engine.handleLine(&d, a, &out.writer, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\"}");
    try engine.handleLine(&d, a, &out.writer, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{\"prompt\":\"x\"}}");
    const bytes = out.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"protocolVersion\":1,\"agentCapabilities\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "messageId") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "state_update") == null);
}
