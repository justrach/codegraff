//! One presentation-only notice per load. Transcript gaps and the opt-in
//! checkpoint can describe the same batch: never add their counts together.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const main = @import("main.zig");
const receipts = @import("acp_receipts.zig");
const index = @import("session_index.zig");

/// Lives on the root only, not in a process-global cache or the session file.
/// The model may consume the gap counters on a wake before the next human turn.
pub const Pending = struct {
    owner: u64,
    reads: u16,
    effects: u16,
    checkpoint: receipts.Recovery,

    fn review(self: Pending) bool {
        return self.effects != 0 or self.checkpoint == .review;
    }

    fn text(self: Pending, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        w.writeAll("Session recovery: ") catch unreachable;
        if (self.reads != 0) w.print("Interrupted reads: {d}. ", .{self.reads}) catch unreachable;
        if (self.effects != 0) w.print("Unknown action outcomes: {d}. ", .{self.effects}) catch unreachable;
        if (self.checkpoint == .review) {
            w.writeAll("An interrupted checkpoint has possible side effects. ") catch unreachable;
        } else if (self.checkpoint == .interrupted) w.writeAll("An earlier checkpoint was interrupted. ") catch unreachable;
        if (self.review()) {
            w.writeAll("Check files, jobs and external state before repeating any action.") catch unreachable;
        } else if (self.reads != 0) {
            w.writeAll("Refresh only the reads you still need.") catch unreachable;
        } else {
            w.writeAll("Review saved results before continuing.") catch unreachable;
        }
        w.writeAll(" No actions were replayed.") catch unreachable;
        return w.buffered();
    }
};

fn owner(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, name);
}

/// Look for an existing receipt only beside the actual loaded snapshot.
/// A home-origin, legacy or imported save must not borrow a cwd namesake.
pub fn loaded(root: *Agent, base: std.Io.Dir, path: []const u8, local: bool, imported: bool) void {
    if (root.sub or imported) return;
    const target = @import("session_workspaces.zig").parseTarget(path);
    const file = std.fs.path.basename(path);
    if (!std.mem.endsWith(u8, file, index.session_ext)) return;
    const name = file[0 .. file.len - index.session_ext.len];
    const adjacent = local and (target != null or std.mem.startsWith(u8, path, index.sessions_dir ++ "/"));
    const checkpoint = if (adjacent) receipts.recovery(root.gpa, root.io, base, name) else receipts.Recovery.none;
    const gaps = &root.health.gaps;
    if (gaps.reads == 0 and gaps.effects == 0 and checkpoint == .none) return;
    gaps.notice = .{ .owner = owner(name), .reads = gaps.reads, .effects = gaps.effects, .checkpoint = checkpoint };
}

pub fn dismissed(root: *Agent) void {
    const notice = root.health.gaps.notice orelse return;
    if (notice.owner != owner(root.session_name)) return;
    if (notice.reads == 0 and notice.effects == 0) {
        root.health.gaps.notice = null;
    } else root.health.gaps.notice.?.checkpoint = .none;
}

/// Take before task_health.beforeRequest consumes the separate model reminder.
/// A synthetic wake may run that request but cannot consume the human notice.
pub fn beginTurn(root: *Agent) ?Pending {
    const pending = root.health.gaps.notice orelse return null;
    if (root.sub or root.call_kind != .root) return null;
    root.health.gaps.notice = null;
    if (pending.owner != owner(root.session_name)) return null;
    const items = root.messages.items;
    if (root.review_mode or items.len == 0 or !@import("session_peer.zig").isHumanUserTurn(items[items.len - 1])) return pending;
    var buf: [384]u8 = undefined;
    if (root.steer_inbox) |inbox| {
        acp(inbox, root.session_name, pending.text(&buf)) catch {};
    } else if (!main.json_mode and !main.unattended and !root.stream_quiet) {
        @import("engine_sink.zig").forAgent(root).emit(root.io, .{ .session_notice = .{
            .text = pending.text(&buf),
            .tone = if (pending.review()) .warn else .dim,
        } });
    }
    return null;
}

/// LiveTurn owns these pointers until after runTurn returns. As for its
/// writeNotice, use the turn output lock, never the root's JSONL event writer.
fn acp(inbox: *@import("acp_inbox.zig").Inbox, name: []const u8, text: []const u8) !void {
    const proto = @import("acp_protocol.zig");
    const sid = inbox.live_session orelse return;
    if (!std.mem.eql(u8, name, sid)) return;
    const w = inbox.out orelse return;
    const lock = inbox.output_lock orelse return;
    lock.lockUncancelable(inbox.io);
    defer lock.unlock(inbox.io);
    if (@import("acp_v2.zig").on()) {
        try proto.writeNotification(w, "session/update", .{ .sessionId = sid, .update = .{ .sessionUpdate = "notice", .severity = "info", .title = text } });
    } else {
        var buf: [386]u8 = undefined;
        try proto.writeSessionUpdate(w, sid, try std.fmt.bufPrint(&buf, "{s}\n\n", .{text}));
    }
    try w.flush();
}
