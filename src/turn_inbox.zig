//! Step-boundary inbox: peer mail, jobs, schedule, channel workers, and
//! REPL steer. One call from `Agent.runTurn` so a follow-up typed during
//! tools lands as the next user message in the same turn (not the next
//! prompt after `runTurn` returns). Force-steers stay queued for the
//! interrupt path. TUI follow-ups still drain after the job.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const repl_glue = @import("repl_glue.zig");
const session_wake = @import("session_wake.zig");
const main_mod = @import("main.zig");

pub fn deliver(self: *Agent) !void {
    @import("peer_wake_loop.zig").placeWaitingBeforeHuman(self);
    @import("peer_channel.zig").deliverInbound(self);
    try @import("subagent_feedback.zig").deliverToAgent(self);
    @import("job_notify.zig").deliver(self);
    _ = try @import("run_idle.zig").deliver(self); // headless roots: finished background subagents
    @import("schedule.zig").deliver(self);
    @import("channel_worker.zig").deliver(self);
    @import("hot_context.zig").deliver(self); // #1333: changed ambient keys, before the prompt
    @import("prompt_trim_gui.zig").deliver(self); // ADR 0403: full GUI rules once GUI work is in play
    _ = deliverSteers(self);
}

/// Soft steer only: `force` stays at the head of `g_steer_queue` so the
/// REPL interrupt path still sees it after this turn unwinds. Slash commands
/// (`/compact`, `/model`, etc.) also stay queued for `mainloop.zig` so they
/// execute as commands rather than being injected as model prompts (#1859).
pub fn popSteerSoft() ?repl_glue.SteerEntry {
    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    const q = &main_mod.g_steer_queue;
    if (!softHead(q.items)) return null;
    return q.orderedRemove(0);
}

/// The head entry is one `popSteerSoft` would take. `steer_now.queued` asks
/// the same question, so a reply is never cut for an entry that delivery
/// leaves queued. Caller holds `repl_glue.steerLock`.
pub fn softHead(items: []const repl_glue.SteerEntry) bool {
    if (items.len == 0 or items[0].force) return false;
    return !repl_glue.isSlashCommandLine(std.mem.trim(u8, items[0].text, " \t\r\n"));
}

/// Deliver the waiting soft prefix together. Otherwise each line left in
/// the queue can immediately supersede the request built for its predecessor.
/// During compaction wait until the temporary history has unwound.
pub fn deliverSteers(self: *Agent) bool {
    if (self.sub) return false;
    var delivered = false;
    while (popSteerSoft()) |entry| {
        injectEntry(self, entry);
        delivered = true;
    }
    return delivered;
}

fn injectEntry(self: *Agent, entry: repl_glue.SteerEntry) void {
    defer std.heap.page_allocator.free(entry.text);
    @import("job_wait.zig").followup_pending.store(false, .release);
    if (@import("subagent_steer.zig").isSubagentSteer(entry.text)) {
        _ = @import("subagent_steer.zig").handleSteerLine(self, self.arena, main_mod.g_out, entry.text) catch "";
        return;
    }
    const before = self.messages.items.len;
    session_wake.injectSteer(self, entry.text);
    if (self.messages.items.len > before) applied(self, entry.text);
}

/// Both queued and native follow-ups commit at a history append, not when
/// taken off the queue or accepted by the transport.
pub fn applied(self: *Agent, text: []const u8) void {
    @import("turn_lifecycle.zig").phase(self, .steering);
    @import("turn_lifecycle.zig").applied(self, text);
}

test "deliverSteers injects a burst in order and leaves force queued" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const drop = struct {
        fn emit(_: *anyopaque, _: @import("engine_sink.zig").Stamped) void {}
    };
    const vt = @import("engine_sink.zig").VTable{ .emit = drop.emit, .durable = false };
    var root: Agent = undefined;
    root.sub = false;
    root.arena = arena_state.allocator();
    root.messages = std.json.Array.init(arena_state.allocator());
    root.sink = .{ .ctx = undefined, .vt = &vt };

    const page = std.heap.page_allocator;
    const soft = try page.dupe(u8, "also run the tests");
    const second = try page.dupe(u8, "then report");
    const force = try page.dupe(u8, "stop");
    repl_glue.steerLock();
    for (main_mod.g_steer_queue.items) |e| page.free(e.text);
    main_mod.g_steer_queue.clearRetainingCapacity();
    try main_mod.g_steer_queue.append(page, .{ .text = soft, .force = false });
    try main_mod.g_steer_queue.append(page, .{ .text = second, .force = false });
    try main_mod.g_steer_queue.append(page, .{ .text = force, .force = true });
    repl_glue.steerUnlock();
    defer {
        repl_glue.steerLock();
        for (main_mod.g_steer_queue.items) |e| page.free(e.text);
        main_mod.g_steer_queue.clearRetainingCapacity();
        repl_glue.steerUnlock();
    }

    try std.testing.expect(deliverSteers(&root));
    try std.testing.expectEqual(@as(usize, 2), root.messages.items.len);
    try std.testing.expectEqualStrings("also run the tests", root.messages.items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("then report", root.messages.items[1].object.get("content").?.string);

    repl_glue.steerLock();
    defer repl_glue.steerUnlock();
    try std.testing.expectEqual(@as(usize, 1), main_mod.g_steer_queue.items.len);
    try std.testing.expect(main_mod.g_steer_queue.items[0].force);
}

test {
    _ = @import("steer_now.zig");
}

test "deliverSteers is a no-op on subagents" {
    var root: Agent = undefined;
    root.sub = true;
    try std.testing.expect(!deliverSteers(&root));
}

test "popSteerSoft leaves an empty queue alone" {
    repl_glue.steerLock();
    for (main_mod.g_steer_queue.items) |e| std.heap.page_allocator.free(e.text);
    main_mod.g_steer_queue.clearRetainingCapacity();
    repl_glue.steerUnlock();
    try std.testing.expect(popSteerSoft() == null);
}

test "#1859 popSteerSoft leaves slash commands queued for mainloop" {
    const page = std.heap.page_allocator;
    const cmd = try page.dupe(u8, "/compact");
    repl_glue.steerLock();
    for (main_mod.g_steer_queue.items) |e| page.free(e.text);
    main_mod.g_steer_queue.clearRetainingCapacity();
    try main_mod.g_steer_queue.append(page, .{ .text = cmd, .force = false });
    repl_glue.steerUnlock();
    defer {
        repl_glue.steerLock();
        for (main_mod.g_steer_queue.items) |e| page.free(e.text);
        main_mod.g_steer_queue.clearRetainingCapacity();
        repl_glue.steerUnlock();
    }
    try std.testing.expect(popSteerSoft() == null);
}
