//! Agents that share a plan credential and hit its quota cap together: the
//! first promotes the parked fallback credential, the rest move onto it too
//! instead of failing, and nobody promotes twice or loops on a spent key.

const std = @import("std");

const Agent = @import("agent.zig").Agent;
const failover = @import("credential_failover.zig");
const quota = @import("agent_request_quota.zig");
const Keys = @import("provider.zig").Keys;

const n_agents = 8;
const cap_type = "insufficient_quota";
const cap_msg = "You exceeded your current quota";

/// One agent with its own arena and notice writer, as each worker thread has.
const Seat = struct {
    state: std.heap.ArenaAllocator,
    agent: Agent,
    notices: std.Io.Writer.Allocating,
    first: anyerror!bool = false,
    second: anyerror!bool = false,

    fn init(seat: *Seat, provider_id: []const u8, model: []const u8, key: []const u8, source: Keys.CredentialSource, sub: bool) !void {
        seat.* = .{ .state = .init(std.heap.page_allocator), .agent = undefined, .notices = undefined };
        const a = seat.state.allocator();
        seat.agent = try @import("agent_request_body_responses.zig").testAgentFor(a, provider_id, .openai, model);
        seat.agent.provider.api_key = key;
        seat.agent.provider.source = source;
        seat.agent.sub = sub;
        seat.notices = .init(a);
        seat.agent.out = &seat.notices.writer;
    }

    fn hitCap(seat: *Seat) anyerror!bool {
        var refreshed = false;
        return quota.handle(&seat.agent, cap_type, null, cap_msg, &refreshed);
    }
};

fn expectedNotice(buf: []u8, provider_id: []const u8, source: Keys.CredentialSource) ![]const u8 {
    return std.fmt.bufPrint(buf, "[⚠ your {s} plan is out of quota — switching to the {s} API key for the rest of this session. Calls now bill PER TOKEN.]\n", .{ provider_id, source.label() });
}

/// N agents on one plan credential, all released at once onto the cap.
fn capAll(seats: []Seat) !void {
    var go: std.atomic.Value(bool) = .init(false);
    var threads: [n_agents]std.Thread = undefined;
    for (seats, threads[0..seats.len]) |*seat, *t| t.* = try std.Thread.spawn(.{}, struct {
        fn run(s: *Seat, g: *std.atomic.Value(bool)) void {
            while (!g.load(.acquire)) std.atomic.spinLoopHint();
            s.first = s.hitCap();
        }
    }.run, .{ seat, &go });
    go.store(true, .release);
    for (threads[0..seats.len]) |t| t.join();
}

test "sibling agents on one exhausted plan all move to the promoted credential" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    failover.resetForTest();
    defer failover.resetForTest();
    failover.park("xai", "sk-metered", .environment);

    const seats = try std.testing.allocator.alloc(Seat, n_agents);
    defer std.testing.allocator.free(seats);
    for (seats) |*s| try s.init("xai", "test-model", "plan-token", .login, true);
    defer for (seats) |*s| s.state.deinit();

    try capAll(seats);
    var retried: usize = 0;
    for (seats) |*s| retried += @intFromBool(s.first catch false);
    try std.testing.expectEqual(@as(usize, n_agents), retried);
    var buf: [256]u8 = undefined;
    const notice = try expectedNotice(&buf, "xai", .environment);
    for (seats) |*s| {
        // Every agent retries on the promoted credential; none fails the turn.
        try std.testing.expect(try s.first);
        try std.testing.expectEqualStrings("sk-metered", s.agent.provider.api_key);
        try std.testing.expectEqual(Keys.CredentialSource.environment, s.agent.provider.source);
        try std.testing.expectEqualStrings(notice, s.notices.writer.buffered());
    }
    try std.testing.expect(failover.promoted("xai"));
    try std.testing.expectEqual(@as(u32, 1), failover.promotionCount("xai"));
}

test "handOver promotes once under contention and every caller gets the promoted key" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    failover.resetForTest();
    defer failover.resetForTest();
    failover.park("xai", "sk-metered", .environment);
    var firsts: std.atomic.Value(u32) = .init(0);
    var keyed: std.atomic.Value(u32) = .init(0);
    var go: std.atomic.Value(bool) = .init(false);
    var threads: [n_agents]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, struct {
        fn run(f: *std.atomic.Value(u32), k: *std.atomic.Value(u32), g: *std.atomic.Value(bool)) void {
            while (!g.load(.acquire)) std.atomic.spinLoopHint();
            const h = failover.handOver("xai", "plan-token") orelse return;
            if (h.first) _ = f.fetchAdd(1, .monotonic);
            if (std.mem.eql(u8, h.promotion.key, "sk-metered")) _ = k.fetchAdd(1, .monotonic);
        }
    }.run, .{ &firsts, &keyed, &go });
    go.store(true, .release);
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 1), firsts.load(.monotonic));
    try std.testing.expectEqual(@as(u32, n_agents), keyed.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), failover.promotionCount("xai"));
    // The promoted key is never handed to an agent already holding it.
    try std.testing.expect(failover.handOver("xai", "sk-metered") == null);
    // Nothing parked, or an unknown provider: nothing to hand over.
    try std.testing.expect(failover.handOver("kimi", "plan-token") == null);
    try std.testing.expect(failover.handOver("no-such-provider", null) == null);
}

test "a spent fallback with nothing else parked fails every agent once with the usual error" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    failover.resetForTest();
    defer failover.resetForTest();
    failover.park("xai", "sk-metered", .environment);

    // What an agent seated on the metered key gets today when it hits the cap.
    var reference: Seat = undefined;
    try reference.init("xai", "test-model", "sk-metered", .environment, true);
    defer reference.state.deinit();
    try std.testing.expectError(error.ProviderQuotaExceeded, reference.hitCap());

    const seats = try std.testing.allocator.alloc(Seat, n_agents);
    defer std.testing.allocator.free(seats);
    for (seats) |*s| try s.init("xai", "test-model", "plan-token", .login, true);
    defer for (seats) |*s| s.state.deinit();
    try capAll(seats);
    var buf: [256]u8 = undefined;
    const notice = try expectedNotice(&buf, "xai", .environment);
    for (seats) |*s| {
        try std.testing.expect(try s.first);
        // The fallback is capped too: the retry fails, with no further switch.
        try std.testing.expectError(error.ProviderQuotaExceeded, s.hitCap());
        try std.testing.expectEqualStrings(reference.agent.last_api_error.?, s.agent.last_api_error.?);
        try std.testing.expectEqualStrings("sk-metered", s.agent.provider.api_key);
        try std.testing.expectEqualStrings(notice, s.notices.writer.buffered()); // announced once
    }
    try std.testing.expectEqual(@as(u32, 1), failover.promotionCount("xai"));
}

test "with nothing parked every agent on the capped plan fails and nothing is promoted" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    failover.resetForTest();
    defer failover.resetForTest();
    const seats = try std.testing.allocator.alloc(Seat, n_agents);
    defer std.testing.allocator.free(seats);
    for (seats) |*s| try s.init("xai", "test-model", "plan-token", .login, true);
    defer for (seats) |*s| s.state.deinit();
    try capAll(seats);
    for (seats) |*s| {
        try std.testing.expectError(error.ProviderQuotaExceeded, s.first);
        try std.testing.expectEqualStrings("plan-token", s.agent.provider.api_key);
        try std.testing.expectEqual(@as(usize, 0), s.notices.writer.buffered().len);
    }
    try std.testing.expectEqual(@as(u32, 0), failover.promotionCount("xai"));
}

test "an agent already on the fallback credential never promotes it again" {
    failover.resetForTest();
    defer failover.resetForTest();
    // This provider's metered key bills like the plan, so the billing gate
    // alone would let an agent seated on the parked key ask for it again.
    failover.park("kimi", "sk-kimi", .environment);
    var on_key: Seat = undefined;
    try on_key.init("kimi", "test-model", "sk-kimi", .environment, true);
    defer on_key.state.deinit();
    try std.testing.expectError(error.ProviderQuotaExceeded, on_key.hitCap());
    try std.testing.expect(failover.standingBy("kimi")); // not spent on itself
    try std.testing.expectEqual(@as(u32, 0), failover.promotionCount("kimi"));

    var on_plan: Seat = undefined;
    try on_plan.init("kimi", "test-model", "plan-token", .login, true);
    defer on_plan.state.deinit();
    try std.testing.expect(try on_plan.hitCap());
    try std.testing.expectEqualStrings("sk-kimi", on_plan.agent.provider.api_key);
    // Both agents are now on the promoted key; another cap on either fails.
    try std.testing.expectError(error.ProviderQuotaExceeded, on_plan.hitCap());
    try std.testing.expectError(error.ProviderQuotaExceeded, on_key.hitCap());
    try std.testing.expectEqual(@as(u32, 1), failover.promotionCount("kimi"));
    try std.testing.expectEqual(@as(usize, 0), on_key.notices.writer.buffered().len);
}

test "a single agent's plan handoff is unchanged" {
    failover.resetForTest();
    defer failover.resetForTest();
    failover.park("xai", "sk-metered", .environment);
    var root: Seat = undefined;
    try root.init("xai", "test-model", "plan-token", .login, false);
    defer root.state.deinit();
    try std.testing.expect(try root.hitCap());
    try std.testing.expectEqualStrings("sk-metered", root.agent.provider.api_key);
    try std.testing.expectEqual(Keys.CredentialSource.environment, root.agent.provider.source);
    try std.testing.expectEqualStrings(
        "[⚠ your xai plan is out of quota — switching to the environment API key for the rest of this session. Calls now bill PER TOKEN.]\n",
        root.notices.writer.buffered(),
    );
    try std.testing.expect(failover.promoted("xai") and !failover.standingBy("xai"));
    try std.testing.expectError(error.ProviderQuotaExceeded, root.hitCap());
    try std.testing.expectEqual(@as(u32, 1), failover.promotionCount("xai"));
    try std.testing.expect(failover.promote("xai") == null); // still one-way
}
