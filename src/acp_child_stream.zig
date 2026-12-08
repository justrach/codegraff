//! V2 child messages are contiguous per child, independently of the root's
//! message or other workers' interleaved updates.
const std = @import("std");
const Io = std.Io;
const proto = @import("acp_protocol.zig");
const events = @import("engine_sink.zig");

pub fn writeLinked(w: *Io.Writer, sender: []const u8, recipient: []const u8, text: []const u8) !void {
    const v2 = @import("acp_v2.zig");
    var outgoing_buf: [48]u8 = undefined;
    var incoming_buf: [48]u8 = undefined;
    const outgoing = v2.mint(&outgoing_buf, "agent");
    const incoming = v2.mint(&incoming_buf, "agent");
    const content = .{.{ .type = "text", .text = text }};
    try proto.writeNotification(w, "session/update", .{ .sessionId = sender, .update = .{ .sessionUpdate = "session_message", .messageId = outgoing, .senderSessionId = sender, .recipientSessionId = recipient, .recipientMessageId = incoming, .content = content } });
    try proto.writeNotification(w, "session/update", .{ .sessionId = recipient, .update = .{ .sessionUpdate = "session_message", .messageId = incoming, .senderSessionId = sender, .recipientSessionId = recipient, .senderMessageId = outgoing, .content = content } });
}

pub const Stream = struct {
    kind: enum { none, thought, text } = .none,
    id: [48]u8 = undefined,
    len: usize = 0,
    cwd: []const u8 = "",

    pub fn emit(self: *Stream, w: *Io.Writer, sid: []const u8, stamped: events.Stamped) void {
        switch (stamped.event) {
            .reasoning_delta => |v| self.chunk(w, sid, true, v.text) catch {},
            .text_delta => |v| self.chunk(w, sid, false, v.text) catch {},
            .tool_call_announced => |v| {
                if (std.mem.eql(u8, v.name, "attempt_completion")) return;
                self.kind = .none;
                @import("acp_tool_view.zig").writeCall(w, sid, v.id, v.name, v.input, self.cwd, true) catch {};
            },
            .tool_call_started => |v| {
                if (std.mem.eql(u8, v.name, "attempt_completion")) return;
                if (!v.ask_user) tryWriteStatus(w, sid, v.id, "in_progress");
            },
            .tool_result => |v| {
                if (std.mem.eql(u8, v.name, "attempt_completion")) return;
                self.kind = .none;
                const status = if (v.cancelled) "cancelled" else if (v.is_error) "failed" else "completed";
                @import("acp_view_meta.zig").writeDoneEx(w, sid, v.id, status, v.text, v.run_task, v.images, null) catch {};
            },
            .tool_rejected => |v| {
                self.kind = .none;
                @import("acp_view_meta.zig").writeDone(w, sid, v.id, "failed", v.message, null) catch {};
            },
            else => {},
        }
    }

    fn tryWriteStatus(w: *Io.Writer, sid: []const u8, id: []const u8, status: []const u8) void {
        proto.writeNotification(w, "session/update", .{ .sessionId = sid, .update = .{
            .sessionUpdate = "tool_call_update",
            .toolCallId = id,
            .status = status,
        } }) catch {};
    }

    fn chunk(self: *Stream, w: *Io.Writer, sid: []const u8, thought: bool, raw: []const u8) !void {
        const cleaned = @import("acp_citations.zig").filter(sid, if (thought) .thought else .message, raw);
        defer cleaned.deinit();
        if (cleaned.text.len == 0) return;
        const kind = if (thought) @as(@TypeOf(self.kind), .thought) else .text;
        if (self.kind != kind) {
            self.len = @import("acp_v2.zig").mint(&self.id, if (thought) "thought" else "agent").len;
            self.kind = kind;
        }
        try proto.writeNotification(w, "session/update", .{ .sessionId = sid, .update = .{
            .sessionUpdate = if (thought) "agent_thought_chunk" else "agent_message_chunk",
            .messageId = self.id[0..self.len],
            .content = .{ .type = "text", .text = cleaned.text },
        } });
    }
};
