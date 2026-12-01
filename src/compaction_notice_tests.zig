//! ADR 0371: the in-stream compaction report's "after" figure holds for every
//! compaction, not only the first.

const std = @import("std");
const Value = std.json.Value;
const acp_compaction = @import("acp_compaction.zig");
const context_tokens = @import("context_tokens.zig");
const notice = @import("compaction_notice.zig");

fn blob(a: std.mem.Allocator, fill: u8) !Value {
    const state = try a.alloc(u8, 40_000);
    @memset(state, fill);
    var item: std.json.ObjectMap = .empty;
    try item.put(a, "type", .{ .string = "compaction" });
    try item.put(a, "encrypted_content", .{ .string = state });
    return .{ .object = item };
}

/// The "-> ~N tokens" figure of the last compaction report written to `text`.
fn afterFigure(text: []const u8) !u64 {
    const at = std.mem.lastIndexOf(u8, text, "-> ~") orelse return error.NoReport;
    const rest = text[at + 4 ..];
    const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
    return std.fmt.parseInt(u64, rest[0..end], 10);
}

test "a second in-stream compaction reports what the cut keeps, not zero" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    context_tokens.resetStateCountsForTest();
    defer context_tokens.resetStateCountsForTest();
    var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, "chatgpt-new", .responses, "gpt-6.1-sol");
    agent.messages.clearRetainingCapacity();
    const messages = @import("messages.zig");

    // History after the first cut: the first item, which the provider has
    // since counted (its calibrated share is larger than bytes/16), then a turn.
    const first = try blob(a, 'A');
    try agent.messages.append(first);
    context_tokens.calibrateState(context_tokens.compactionStateIdentity(first), 30_000);
    try agent.messages.append(try messages.textMessage(a, "user", "read the next four files"));
    // The second compaction arrives in a reply.
    const reply_start = agent.messages.items.len;
    try agent.messages.append(try blob(a, 'B'));
    try agent.messages.append(try messages.textMessage(a, "assistant", "the markers are listed"));
    agent.last_context_tokens = 56_000;

    var buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var lock: std.Io.Mutex = .init;
    var sink: acp_compaction.Sink = .{ .out = &out, .output_lock = &lock, .io = std.testing.io, .session_id = "s1" };
    acp_compaction.install(&sink);
    defer acp_compaction.uninstall();
    const caps = try std.json.parseFromSliceLeaky(Value, a, "{\"clientCapabilities\":{\"session\":{\"compaction\":{}}}}", .{});
    acp_compaction.noteInitialize(caps);
    defer acp_compaction.noteInitialize(null);

    notice.afterReply(&agent, reply_start);
    const after = try afterFigure(out.buffered());
    // What the cut keeps besides the server's state: the reply, the system
    // prompt and the tools. Never zero, never the uncut history.
    try std.testing.expect(after > 0);
    try std.testing.expect(after < 56_000);
}

test "a child's in-stream compaction does not make the root report its own twice" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const messages = @import("messages.zig");
    var root = try @import("agent_request_body_responses.zig").testAgentFor(a, "chatgpt-new", .responses, "gpt-6.1-sol");
    root.messages.clearRetainingCapacity();
    const root_item = try blob(a, 'R');
    try root.messages.append(root_item);
    notice.afterReply(&root, 0);
    var child = try @import("agent_request_body_responses.zig").testAgentFor(a, "chatgpt-new", .responses, "gpt-6.1-sol");
    child.sub = true;
    child.messages.clearRetainingCapacity();
    try child.messages.append(try messages.textMessage(a, "user", "child task"));
    try child.messages.append(try blob(a, 'C'));
    notice.afterReply(&child, 1);
    // The root's later cut to its own item was already reported on arrival.
    try std.testing.expect(!notice.cutNeedsReport(root_item));
}

fn useV2() !void {
    const v2 = @import("acp_v2.zig");
    v2.gate = true;
    var params: std.json.ObjectMap = .empty;
    defer params.deinit(std.testing.allocator);
    try params.put(std.testing.allocator, "protocolVersion", .{ .integer = 2 });
    v2.negotiate(.{ .object = params }, 1);
}

fn useV1() void {
    const v2 = @import("acp_v2.zig");
    v2.negotiate(null, 0);
    v2.gate = null;
}

test "v2: the prune is reported like v1, and a worker's compaction never reaches the root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try useV2();
    defer useV1();
    acp_compaction.noteInitialize(null); // a v2 client needs no v1 capability
    var buf: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var lock: std.Io.Mutex = .init;
    var sink: acp_compaction.Sink = .{ .out = &out, .output_lock = &lock, .io = std.testing.io, .session_id = "root" };
    acp_compaction.install(&sink);
    defer acp_compaction.uninstall();

    // The deterministic prune: one compaction, in_progress then completed.
    var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, "test", .openai, "test");
    agent.provider.context = 100_000;
    const big = try a.alloc(u8, 30_000);
    @memset(big, 'A');
    for (0..12) |i| try agent.messages.append(try @import("messages.zig").toolResultMessage(a, .openai, try std.fmt.allocPrint(a, "c{d}", .{i}), big, false));
    try std.testing.expect(agent.autoCompact(std.testing.io));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.buffered(), "\"sessionUpdate\":\"compaction_update\""));
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "deterministic tool-result prune") != null);

    // A worker's own in-stream compaction writes nothing to the root session.
    out = .fixed(&buf);
    var child = try @import("agent_request_body_responses.zig").testAgentFor(a, "chatgpt-new", .responses, "gpt-6.1-sol");
    child.sub = true;
    child.messages.clearRetainingCapacity();
    try child.messages.append(try blob(a, 'W'));
    notice.afterReply(&child, 0);
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
}
