//! Act on a new message mid-reply. A follow-up the user sends while the model
//! is still streaming supersedes that reply: the stream is cut, the partial
//! answer (never committed to history) is dropped, and the request is rebuilt
//! with the follow-up appended. Tools that are already running finish first,
//! and the follow-up then lands at the next step boundary as before.
//!
//! GPT-6 over the Responses WebSocket keeps its server-side `response.steer`
//! (agent_ws_steer.zig), so the WebSocket path supersedes only models without
//! it. Follow-ups reach this queue from the line REPL's stdin scan and from
//! the TUI (tui_launch's steer hand-off).

const std = @import("std");
const Agent = @import("agent.zig").Agent;
const main_mod = @import("main.zig");
const repl_glue = @import("repl_glue.zig");

/// Snapshot the eligibility of this blocking read on the turn thread. The
/// watchdog only consults the locked queue, never the agent or its tools.
/// Take a fresh snapshot per event: an early tool may now own the stream.
pub const Wake = union(enum) {
    off,
    reply: usize,
    compact: u64,

    pub fn forRead(self: *const Agent) Wake {
        if (self.sub or self.call_kind != .root) return .off;
        if (self.compaction_request) return .{ .compact = self.compact_steer_room };
        if (@import("agent_async_tools.zig").started(self)) return .off;
        if (@import("http.zig").RetryPlan.no_model_resends) return .off;
        return .{ .reply = self.steer_idle_depth };
    }

    pub fn ready(wake: Wake) bool {
        switch (wake) {
            .off => return false,
            .compact => |room| return compactPending(room),
            .reply => |idle_depth| {
                repl_glue.steerLock();
                defer repl_glue.steerUnlock();
                const items = main_mod.g_steer_queue.items;
                return items.len > idle_depth and @import("turn_inbox.zig").softHead(items);
            },
        }
    }
};

pub fn pending(self: *const Agent) bool {
    return !self.compaction_request and Wake.forRead(self).ready();
}

/// The head of the follow-up queue is one delivery will take: soft, and not
/// a slash command (#1859 leaves those queued to run as commands after the
/// turn). Shares turn_inbox.softHead so cutting and delivery cannot disagree.
pub fn queued() bool {
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    return @import("turn_inbox.zig").softHead(main_mod.g_steer_queue.items);
}

/// A quiet preflight cannot take a steer itself. Its transport can yield
/// to the real request only when the waiting text fits. Watchdogs get the
/// immutable headroom, never a pointer to the agent or its history.
pub fn compactPending(room: u64) bool {
    if (room == 0) return false;
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    const items = main_mod.g_steer_queue.items;
    const softHead = @import("turn_inbox.zig").softHead;
    var left = room;
    for (items, 0..) |entry, i| {
        if (!softHead(items[i..])) break;
        // Conservatively charge a token per byte, plus message framing.
        const cost = entry.text.len +| 32;
        if (cost > left) return false;
        left -= cost;
    }
    return left < room;
}

test "#2043: preflight steering checks the entire deliverable prefix and leaves it queued" {
    clearQueue();
    defer clearQueue();
    try std.testing.expect(!compactPending(1000));
    try std.testing.expect(send("change direction"));
    try std.testing.expect(!compactPending(0));
    try std.testing.expect(compactPending(60));
    try std.testing.expect(send("check the result"));
    try std.testing.expect(!compactPending(60));
    try std.testing.expect(send("/compact"));
    try std.testing.expect(compactPending(100)); // the command is not model input
    try std.testing.expectEqual(@as(usize, 3), depth());
    clearQueue();
    try std.testing.expect(send("/compact"));
    try std.testing.expect(!compactPending(100));
}

fn depth() usize {
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    return main_mod.g_steer_queue.items.len;
}

/// The stream was cut for a follow-up: hand it (and anything else waiting)
/// to the conversation and rebuild the request. Always true: the caller
/// rebuilds even when delivery found nothing left to add, because the cut
/// already dropped the partial reply.
pub fn supersede(self: *Agent) bool {
    self.partial_text.clearRetainingCapacity(); // the fresh stream restarts the reply, no concat
    const messages_before = self.messages.items.len;
    const depth_before = depth();
    @import("turn_inbox.zig").deliver(self) catch {};
    settleCut(self, messages_before, depth_before);
    self.closeCodexWs(); // a codex WS chain is keyed on the abandoned response
    if (self.tracer) |t| t.note("steer", if (self.steer_idle_depth != 0)
        "a follow-up cut delivered nothing; no further cuts until another line is queued"
    else
        "a follow-up superseded the streaming reply; request rebuilt");
    return true;
}

/// Backstop: a cut that neither added to history nor took from the queue
/// would repeat on every rebuilt request. Latch the queue depth so the
/// rebuilt reply streams to its end; a line typed after it may still cut.
fn settleCut(self: *Agent, messages_before: usize, depth_before: usize) void {
    const now = depth();
    const delivered = self.messages.items.len != messages_before or now < depth_before;
    self.steer_idle_depth = if (delivered) 0 else @max(now, 1);
}

/// The TUI hands a mid-turn follow-up to the running turn. Page-allocated,
/// like the line REPL's entries (turn_inbox frees them the same way).
pub fn send(text: []const u8) bool {
    return enqueue(text, false);
}

/// Set the wake flag before the turn can take and clear the queue entry.
pub fn sendFollowup(text: []const u8) bool {
    return enqueue(text, true);
}

fn enqueue(text: []const u8, wake: bool) bool {
    const owned = std.heap.page_allocator.dupe(u8, text) catch return false;
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    main_mod.g_steer_queue.append(std.heap.page_allocator, .{ .text = owned, .force = false }) catch {
        std.heap.page_allocator.free(owned);
        return false;
    };
    if (wake) @import("job_wait.zig").noteFollowup();
    return true;
}

/// Put follow-ups back at the head of the queue, in order: a steer the server
/// rejected, or one a failed stream never delivered (agent_ws_steer). Takes
/// the page-allocated texts; one the queue cannot hold is dropped.
pub fn requeue(texts: []const []const u8) void {
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    var at: usize = 0;
    for (texts) |t| {
        main_mod.g_steer_queue.insert(std.heap.page_allocator, at, .{ .text = t, .force = false }) catch {
            std.heap.page_allocator.free(t);
            continue;
        };
        at += 1;
    }
}

/// Soft follow-ups the finished turn never delivered (they arrived after its
/// last reply), moved out for the frontend to run as the next turn. Force
/// entries stay for the interrupt path.
pub fn reclaim(gpa: std.mem.Allocator, out: *std.array_list.Managed([]const u8)) void {
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    const q = &main_mod.g_steer_queue;
    var i: usize = 0;
    while (i < q.items.len) {
        const e = q.items[i];
        if (e.force) {
            i += 1;
            continue;
        }
        const copy = gpa.dupe(u8, e.text) catch {
            i += 1;
            continue;
        };
        out.append(copy) catch {
            gpa.free(copy);
            i += 1;
            continue;
        };
        std.heap.page_allocator.free(e.text);
        _ = q.orderedRemove(i);
    }
}

fn clearQueue() void {
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    for (main_mod.g_steer_queue.items) |e| std.heap.page_allocator.free(e.text);
    main_mod.g_steer_queue.clearRetainingCapacity();
}

test "only a soft follow-up at the head supersedes a root turn request" {
    clearQueue();
    defer clearQueue();
    var root: Agent = undefined;
    root.sub = false;
    root.call_kind = .root;
    root.compaction_request = false;
    root.async_tools = null;
    root.steer_idle_depth = 0;
    try std.testing.expect(!pending(&root));

    try std.testing.expect(send("also run the tests"));
    try std.testing.expect(pending(&root));
    root.compaction_request = true; // the summary call is not the user's reply
    try std.testing.expect(!pending(&root));
    root.compaction_request = false;
    root.call_kind = .title;
    try std.testing.expect(!pending(&root));
    root.call_kind = .root;
    root.sub = true;
    try std.testing.expect(!pending(&root));
    root.sub = false;

    clearQueue();
    const force = try std.heap.page_allocator.dupe(u8, "stop");
    repl_glue.steerLock();
    try main_mod.g_steer_queue.append(std.heap.page_allocator, .{ .text = force, .force = true });
    repl_glue.steerUnlock();
    try std.testing.expect(!pending(&root)); // force interrupts; it never rebuilds
}

test "a queued slash command never cuts the reply; it stays queued for the REPL" {
    clearQueue();
    defer clearQueue();
    var root: Agent = undefined;
    root.sub = false;
    root.call_kind = .root;
    root.compaction_request = false;
    root.async_tools = null;
    root.steer_idle_depth = 0;

    // Delivery leaves a slash command queued (#1859), so a cut for it would
    // deliver nothing and repeat on every rebuilt request.
    try std.testing.expect(send("/help"));
    try std.testing.expect(!queued());
    try std.testing.expect(!pending(&root));
    try std.testing.expect(@import("turn_inbox.zig").popSteerSoft() == null);
    try std.testing.expectEqual(@as(usize, 1), depth());

    // Text behind it waits too: delivery is head-first, so cutting would not help.
    try std.testing.expect(send("and then the tests"));
    try std.testing.expect(!pending(&root));

    // An absolute path is a prompt, not a command, and still supersedes.
    clearQueue();
    try std.testing.expect(send("/Users/me/notes.txt summarize this"));
    try std.testing.expect(queued());
    try std.testing.expect(pending(&root));
}

test "a cut that delivered nothing does not cut again until another line is queued" {
    clearQueue();
    defer clearQueue();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var root: Agent = undefined;
    root.sub = false;
    root.call_kind = .root;
    root.compaction_request = false;
    root.async_tools = null;
    root.steer_idle_depth = 0;
    root.messages = std.json.Array.init(arena_state.allocator());

    try std.testing.expect(send("an entry delivery could not take"));
    try std.testing.expect(pending(&root));
    settleCut(&root, root.messages.items.len, depth()); // nothing added, nothing taken
    try std.testing.expectEqual(@as(usize, 1), root.steer_idle_depth);
    try std.testing.expect(!pending(&root)); // the rebuilt reply streams to its end

    try std.testing.expect(send("a newer follow-up"));
    try std.testing.expect(pending(&root)); // a new line may still cut once

    // A cut that delivered (history grew) clears the latch.
    try root.messages.append(.{ .string = "delivered" });
    settleCut(&root, 0, depth());
    try std.testing.expectEqual(@as(usize, 0), root.steer_idle_depth);
    // So does one that took from the queue without adding to history.
    root.steer_idle_depth = 2;
    settleCut(&root, root.messages.items.len, depth() + 1);
    try std.testing.expectEqual(@as(usize, 0), root.steer_idle_depth);
}

test "reclaim moves undelivered soft follow-ups out and leaves force behind" {
    clearQueue();
    defer clearQueue();
    try std.testing.expect(send("first"));
    const force = try std.heap.page_allocator.dupe(u8, "stop");
    repl_glue.steerLock();
    try main_mod.g_steer_queue.append(std.heap.page_allocator, .{ .text = force, .force = true });
    repl_glue.steerUnlock();
    try std.testing.expect(send("second"));

    var out = std.array_list.Managed([]const u8).init(std.testing.allocator);
    defer {
        for (out.items) |t| std.testing.allocator.free(t);
        out.deinit();
    }
    reclaim(std.testing.allocator, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("first", out.items[0]);
    try std.testing.expectEqualStrings("second", out.items[1]);
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    try std.testing.expectEqual(@as(usize, 1), main_mod.g_steer_queue.items.len);
    try std.testing.expect(main_mod.g_steer_queue.items[0].force);
}
