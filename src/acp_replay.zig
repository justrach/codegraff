//! Project saved provider history onto ACP's user-visible replay stream.
//! This never invokes a tool: orphaned calls become failed historical rows.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const proto = @import("acp_protocol.zig");
const util = @import("util.zig");
const session_peer = @import("session_peer.zig");
const v2 = @import("acp_v2.zig");

/// `viewed`: announced through the live tool view, so an edit carries its diff.
const Call = struct { id: []const u8, name: []const u8 = "", viewed: bool = false, finished: bool = false };

/// A saved call's input: an object (`tool_use.input`) or the JSON string
/// Chat and Responses histories keep in `arguments`.
fn callInput(arena: Allocator, raw: ?Value) ?Value {
    const value = raw orelse return null;
    if (value == .string) return std.json.parseFromSliceLeaky(Value, arena, value.string, .{ .allocate = .alloc_always }) catch null;
    return value;
}

fn field(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return util.strFieldObj(obj, key);
}

fn visibleText(arena: Allocator, value: Value) ![]const u8 {
    if (value == .string) return value.string;
    if (value == .object) {
        const o = value.object;
        if (field(o, "text")) |text| return text;
        if (o.get("content")) |content| return visibleText(arena, content);
        return "";
    }
    if (value != .array) return "";
    var result: std.ArrayList(u8) = .empty;
    for (value.array.items) |part| {
        const text = try visibleText(arena, part);
        if (text.len == 0) continue;
        if (result.items.len > 0) try result.append(arena, '\n');
        try result.appendSlice(arena, text);
    }
    return result.items;
}

fn message(w: *Io.Writer, sid: []const u8, role: []const u8, raw: []const u8) !void {
    const cleaned = @import("acp_citations.zig").whole(raw);
    defer cleaned.deinit();
    const text = cleaned.text;
    if (text.len == 0) return;
    if (v2.on()) {
        // Full-content upserts need no `content: []` reset before them.
        var id: [48]u8 = undefined;
        const user = std.mem.eql(u8, role, "user");
        return proto.writeNotification(w, "session/update", .{ .sessionId = sid, .update = .{
            .sessionUpdate = if (user) "user_message" else "agent_message",
            .messageId = v2.mint(&id, if (user) "user" else "agent"),
            .content = .{.{ .type = "text", .text = text }},
        } });
    }
    try proto.writeNotification(w, "session/update", .{
        .sessionId = sid,
        .update = .{
            .sessionUpdate = if (std.mem.eql(u8, role, "user")) "user_message_chunk" else "agent_message_chunk",
            .content = .{ .type = "text", .text = text },
        },
    });
}

fn beginCall(arena: Allocator, w: *Io.Writer, sid: []const u8, calls: *std.ArrayList(Call), id: []const u8, name: []const u8, input: ?Value) !void {
    for (calls.items) |c| if (std.mem.eql(u8, c.id, id)) return;
    // ADR 0382: a replayed call is the row the live turn drew (title, kind,
    // locations, rawInput, edit diffs), not a bare tool name of kind `other`.
    const viewed = if (input) |value| value == .object else false;
    try calls.append(arena, .{ .id = id, .name = name, .viewed = viewed });
    if (viewed) return @import("acp_tool_view.zig").writeCall(w, sid, id, name, input.?, @import("main.zig").g_cwd_display, v2.on());
    try proto.writeNotification(w, "session/update", .{
        .sessionId = sid,
        .update = .{
            .sessionUpdate = if (v2.on()) "tool_call_update" else "tool_call",
            .toolCallId = id,
            .title = name,
            .kind = "other",
            .status = "in_progress",
        },
    });
}

fn finishCall(arena: Allocator, w: *Io.Writer, sid: []const u8, calls: *std.ArrayList(Call), id: []const u8, output: Value, failed: bool) !void {
    try beginCall(arena, w, sid, calls, id, "Tool result", null);
    var call: Call = .{ .id = id };
    for (calls.items) |*c| if (std.mem.eql(u8, c.id, id)) {
        c.finished = true;
        call = c.*;
        break;
    };
    const text = try visibleText(arena, output);
    // As live (acp_stream.zig): a successful native edit keeps its announced
    // diff; result text in the update would replace it.
    const kept_diff = !failed and call.viewed and (std.mem.eql(u8, call.name, "edit_file") or std.mem.eql(u8, call.name, "write_file"));
    if (text.len > 0 and !kept_diff) {
        try @import("acp_view_meta.zig").writeDone(w, sid, id, if (failed) "failed" else "completed", text, null);
    } else {
        try proto.writeNotification(w, "session/update", .{
            .sessionId = sid,
            .update = .{ .sessionUpdate = "tool_call_update", .toolCallId = id, .status = if (failed) "failed" else "completed" },
        });
    }
}

fn isError(obj: std.json.ObjectMap) bool {
    const v = obj.get("is_error") orelse obj.get("isError") orelse return false;
    return v == .bool and v.bool;
}

fn resultFailed(obj: std.json.ObjectMap, output: Value) bool {
    if (isError(obj)) return true;
    // OpenAI Chat has no error bit; the harness persists failed tool results
    // with this exact prefix. Responses output has no lossless status field.
    return output == .string and std.mem.startsWith(u8, output.string, "[error] ");
}

fn replayPart(arena: Allocator, w: *Io.Writer, sid: []const u8, calls: *std.ArrayList(Call), role: []const u8, part: Value) !void {
    if (part != .object) {
        if (part == .string) try message(w, sid, role, part.string);
        return;
    }
    const obj = part.object;
    const typ = field(obj, "type") orelse "";
    if (std.mem.eql(u8, typ, "tool_use") or std.mem.eql(u8, typ, "function_call")) {
        const id = field(obj, "id") orelse field(obj, "call_id") orelse return;
        try beginCall(arena, w, sid, calls, id, field(obj, "name") orelse "Tool call", callInput(arena, obj.get("input") orelse obj.get("arguments")));
        return;
    }
    if (std.mem.eql(u8, typ, "tool_result") or std.mem.eql(u8, typ, "function_call_output")) {
        const id = field(obj, "tool_use_id") orelse field(obj, "call_id") orelse return;
        const output = obj.get("content") orelse obj.get("output") orelse .null;
        try finishCall(arena, w, sid, calls, id, output, resultFailed(obj, output));
        return;
    }
    if (std.mem.eql(u8, typ, "text") or std.mem.eql(u8, typ, "input_text") or std.mem.eql(u8, typ, "output_text")) {
        if (field(obj, "text")) |text| try message(w, sid, role, text);
    }
}

/// Replay the persisted conversation in order, preserving human/assistant
/// roles and completed/failed tool evidence across Anthropic, OpenAI Chat,
/// and Responses histories. Opaque reasoning and provider metadata stay out.
pub fn replay(arena: Allocator, w: *Io.Writer, sid: []const u8, messages: []const Value) !void {
    var calls: std.ArrayList(Call) = .empty;
    for (messages) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const typ = field(obj, "type") orelse "";
        if (std.mem.eql(u8, typ, "function_call") or std.mem.eql(u8, typ, "function_call_output")) {
            try replayPart(arena, w, sid, &calls, "assistant", item);
            continue;
        }
        const role = field(obj, "role") orelse continue;
        if (std.mem.eql(u8, role, "user") and !session_peer.isHumanUserTurn(item)) continue;
        if (std.mem.eql(u8, role, "tool")) {
            const id = field(obj, "tool_call_id") orelse continue;
            const output = obj.get("content") orelse .null;
            try finishCall(arena, w, sid, &calls, id, output, resultFailed(obj, output));
            continue;
        }
        if (!std.mem.eql(u8, role, "user") and !std.mem.eql(u8, role, "assistant")) continue;
        if (obj.get("content")) |content| {
            if (content == .array) {
                for (content.array.items) |part| try replayPart(arena, w, sid, &calls, role, part);
            } else try replayPart(arena, w, sid, &calls, role, content);
        }
        if (obj.get("tool_calls")) |tool_calls| if (tool_calls == .array) {
            for (tool_calls.array.items) |call| {
                if (call != .object) continue;
                const id = field(call.object, "id") orelse continue;
                const function = call.object.get("function") orelse .null;
                const name = if (function == .object) field(function.object, "name") orelse "Tool call" else "Tool call";
                const input = if (function == .object) callInput(arena, function.object.get("arguments")) else null;
                try beginCall(arena, w, sid, &calls, id, name, input);
            }
        };
    }
    // A saved tool invocation without a result is historical unfinished work.
    // It must never appear newly running or as a successful recovered job.
    for (calls.items) |call| if (!call.finished) {
        try proto.writeNotification(w, "session/update", .{
            .sessionId = sid,
            .update = .{
                .sessionUpdate = "tool_call_update",
                .toolCallId = call.id,
                .status = "failed",
                .content = .{.{ .type = "content", .content = .{ .type = "text", .text = "Interrupted before a saved result was available." } }},
            },
        });
    };
}

test "ACP load replay keeps roles, tool results, failures, and orphan state" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const saved = try std.json.parseFromSliceLeaky(Value, arena,
        \\[{"role":"user","content":"Please check"},
        \\ {"role":"assistant","content":[{"type":"text","text":"Running"},{"type":"tool_use","id":"ok","name":"shell"}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"ok","content":"done"}]},
        \\ {"role":"assistant","tool_calls":[{"id":"bad","function":{"name":"edit_file"}}]},
        \\ {"role":"tool","tool_call_id":"bad","content":"[error] permission denied"},
        \\ {"type":"function_call","call_id":"orphan","name":"shell"},
        \\ {"role":"assistant","content":"Report"}]
    , .{});
    var out: Io.Writer.Allocating = .init(arena);
    try replay(arena, &out.writer, "saved", saved.array.items);
    const bytes = out.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"sessionUpdate\":\"user_message_chunk\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"text\":\"Please check\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"text\":\"Report\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"toolCallId\":\"ok\",\"status\":\"completed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"toolCallId\":\"bad\",\"status\":\"failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"toolCallId\":\"orphan\",\"status\":\"failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"toolCallId\":\"orphan\",\"status\":\"completed\"") == null);
}

test "ACP load replay draws saved calls like live ones: title, kind, diff kept (ADR 0382)" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const saved = try std.json.parseFromSliceLeaky(Value, arena,
        \\[{"role":"user","content":"Fix it"},
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"e1","name":"edit_file","input":{"path":"/repo/a.zig","old_string":"a - b","new_string":"a + b"}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"e1","content":"replaced 1 occurrence"}]},
        \\ {"role":"assistant","tool_calls":[{"id":"s1","function":{"name":"shell","arguments":"{\"command\":\"zig build test\"}"}}]},
        \\ {"role":"tool","tool_call_id":"s1","content":"all passed"},
        \\ {"type":"function_call","call_id":"r1","name":"read_file","arguments":"{\"path\":\"/repo/b.zig\"}"},
        \\ {"type":"function_call_output","call_id":"r1","output":"[error] not found"}]
    , .{});
    var out: Io.Writer.Allocating = .init(arena);
    try replay(arena, &out.writer, "saved", saved.array.items);
    var edit_done: ?std.json.ObjectMap = null;
    var titles: std.StringHashMapUnmanaged([]const u8) = .empty;
    var kinds: std.StringHashMapUnmanaged([]const u8) = .empty;
    var diff_old: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, out.writer.buffered(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const update = (try std.json.parseFromSliceLeaky(Value, arena, line, .{})).object.get("params").?.object.get("update").?.object;
        const id = util.strFieldObj(update, "toolCallId") orelse continue;
        if (std.mem.eql(u8, util.strFieldObj(update, "sessionUpdate").?, "tool_call")) {
            try titles.put(arena, id, util.strFieldObj(update, "title").?);
            try kinds.put(arena, id, util.strFieldObj(update, "kind").?);
            if (std.mem.eql(u8, id, "e1")) diff_old = util.strFieldObj(update.get("content").?.array.items[0].object, "oldText");
        } else if (std.mem.eql(u8, id, "e1")) edit_done = update;
    }
    try std.testing.expectEqualStrings("/repo/a.zig", titles.get("e1").?);
    try std.testing.expectEqualStrings("edit", kinds.get("e1").?);
    try std.testing.expectEqualStrings("a - b", diff_old.?);
    try std.testing.expectEqualStrings("completed", util.strFieldObj(edit_done.?, "status").?);
    try std.testing.expect(edit_done.?.get("content") == null); // the diff stays
    try std.testing.expectEqualStrings("zig build test", titles.get("s1").?);
    try std.testing.expectEqualStrings("execute", kinds.get("s1").?);
    try std.testing.expectEqualStrings("/repo/b.zig", titles.get("r1").?);
    try std.testing.expectEqualStrings("read", kinds.get("r1").?);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"toolCallId\":\"r1\",\"status\":\"failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"toolCallId\":\"e1\",\"name\":\"edit_file\"") != null);
}

test "ACP load replay never shows orchestrator notices as the user's, on v1 or v2 (ADR 0371)" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // As saved: the phase directive, the turn's answer, then the next prompt
    // and the retirement marker the next turn appended after it.
    const saved = try std.json.parseFromSliceLeaky(Value, arena,
        \\[{"role":"user","content":"Refactor the parser"},
        \\ {"role":"user","_graff_origin":"notification","content":"[orchestrator mode — phase 1: plan]\nCall exit_plan_mode before editing."},
        \\ {"role":"assistant","content":"Answered"},
        \\ {"role":"user","content":"Rename the module"},
        \\ {"role":"user","_graff_origin":"notification","content":"[orchestrator history — retired]\nThe orchestrator directives above belonged to an earlier turn."},
        \\ {"role":"assistant","content":"Renamed"}]
    , .{});
    for ([_]bool{ false, true }) |use_v2| {
        if (use_v2) {
            v2.gate = true;
            var params: std.json.ObjectMap = .empty;
            try params.put(arena, "protocolVersion", .{ .integer = 2 });
            v2.negotiate(.{ .object = params }, 1);
        }
        defer if (use_v2) {
            v2.negotiate(null, 0);
            v2.gate = null;
        };
        var out: Io.Writer.Allocating = .init(arena);
        try replay(arena, &out.writer, "saved", saved.array.items);
        const bytes = out.writer.buffered();
        try std.testing.expect(std.mem.indexOf(u8, bytes, "orchestrator") == null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "Refactor the parser") != null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "Rename the module") != null);
        const user_rows = if (use_v2) "\"sessionUpdate\":\"user_message\"" else "\"sessionUpdate\":\"user_message_chunk\"";
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, user_rows));
    }
}
