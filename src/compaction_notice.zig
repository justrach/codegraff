//! ADR 0371 addendum: compactions that need no model call are reported when
//! they take effect, with the context before and after, through the same
//! trace note (`compact`) and ACP `compaction_update` every other compaction
//! uses.
//!
//! - In-stream server compaction (Responses): the server returns its
//!   compaction item inside an ordinary reply. graff cuts local history to it
//!   later (agent_server_compact.pruneIf, at the next safe point), so the
//!   arrival is reported, and the cut does not report the same compaction
//!   twice. A cut after a reload, in a process that never saw the arrival,
//!   still reports as before.
//! - The deterministic tool-result prune that stays under the line.

const std = @import("std");
const Value = std.json.Value;
const Agent = @import("agent.zig").Agent;
const acp_compaction = @import("acp_compaction.zig");

/// The newest compaction item this process reported on arrival.
var g_reported = std.atomic.Value(u64).init(0);

fn itemKey(item: Value) u64 {
    if (item != .object) return 0;
    for ([_][]const u8{ "encrypted_content", "id" }) |field| {
        const v = item.object.get(field) orelse continue;
        if (v == .string and v.string.len > 0) return std.hash.Wyhash.hash(0x6e6f74, v.string) | 1;
    }
    return 0;
}

/// Trace and ACP report for one compaction that already took effect.
/// `extra` qualifies `after` (e.g. what it cannot count yet).
pub fn report(self: *Agent, what: []const u8, before: u64, after: u64, extra: []const u8) void {
    var buf: [224]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s}: context ~{d} -> ~{d} tokens{s}", .{ what, before, after, extra }) catch what;
    if (self.tracer) |tr| tr.note("compact", line);
    var run = acp_compaction.start(!self.sub and self.call_kind != .title);
    run.finish(.completed, line, null);
}

/// After a turn request: `first_new` is where its reply items start. Reports
/// a server compaction item among them.
pub fn afterReply(self: *Agent, first_new: usize) void {
    if (self.provider.kind != .responses or self.compaction_request) return;
    const items = self.messages.items;
    if (first_new >= items.len) return;
    const k = first_new + (@import("compaction_window.zig").latestBlob(items[first_new..]) orelse return);
    // Only the root reports over ACP, and the record is process-wide: a
    // child's own item must not displace the root's, or the root's later cut
    // would report its compaction a second time.
    const key = itemKey(items[k]);
    if (key != 0 and !self.sub) g_reported.store(key, .release);
    // The server's state is counted only by the next reply that carries it
    // (opaque_state_usage.zig), so `after` is everything else the cut keeps:
    // what follows the item, the system prompt and the tools. Estimated
    // message by message, never as the whole history less the dropped part:
    // an earlier item's calibrated count is not in the whole-history estimate,
    // and the difference read 0 on every compaction after the first. The cut
    // waits for a safe point (pruneIf); until then the meter shows the uncut
    // history, and the note says so.
    const context_tokens = @import("context_tokens.zig");
    const fixed: u64 = @intCast((context_tokens.serializedLen(self.systemPrompt()) +| self.toolsJson().len) / 4);
    const kept = @import("compact_cut.zig").suffixTokens(items, k + 1) +| fixed;
    report(self, "server compacted the context in-stream", self.last_context_tokens, kept, " once local history is cut to its item, plus the server's compaction state");
}

/// pruneIf's cut to `item`: false when its arrival was already reported.
pub fn cutNeedsReport(item: Value) bool {
    const key = itemKey(item);
    return key == 0 or key != g_reported.load(.acquire);
}

test "a compaction item reported on arrival is not reported again by the cut" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var item: std.json.ObjectMap = .empty;
    try item.put(a, "type", .{ .string = "compaction" });
    try item.put(a, "encrypted_content", .{ .string = "state-1" });
    var other = try item.clone(a);
    try other.put(a, "encrypted_content", .{ .string = "state-2" });
    g_reported.store(itemKey(.{ .object = item }), .release);
    defer g_reported.store(0, .release);
    try std.testing.expect(!cutNeedsReport(.{ .object = item }));
    try std.testing.expect(cutNeedsReport(.{ .object = other }));
}

test "a deterministic prune that stays under the line is reported with its before and after" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, "test", .openai, "test");
    agent.provider.context = 100_000; // compaction at 80k
    const big = try a.alloc(u8, 30_000);
    @memset(big, 'A');
    for (0..12) |i| {
        const id = try std.fmt.allocPrint(a, "c{d}", .{i});
        try agent.messages.append(try @import("messages.zig").toolResultMessage(a, .openai, id, big, false));
    }
    var buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var lock: std.Io.Mutex = .init;
    var sink: acp_compaction.Sink = .{ .out = &out, .output_lock = &lock, .io = std.testing.io, .session_id = "s1" };
    acp_compaction.install(&sink);
    defer acp_compaction.uninstall();
    const caps = try std.json.parseFromSliceLeaky(Value, a, "{\"clientCapabilities\":{\"session\":{\"compaction\":{}}}}", .{});
    acp_compaction.noteInitialize(caps);
    defer acp_compaction.noteInitialize(null);

    try std.testing.expect(agent.autoCompact(std.testing.io));
    // Already-sent tool outputs got shorter: a trim to every reader (ADR 0371).
    try std.testing.expectEqual(@as(u32, 1), agent.history_rewrites);
    const text = out.buffered();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "compaction_update"));
    const reported = "\"status\":\"completed\",\"summary\":[{\"type\":\"text\",\"text\":\"deterministic tool-result prune stayed under compactAt: context ~";
    try std.testing.expect(std.mem.indexOf(u8, text, reported) != null);
}
