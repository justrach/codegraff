//! ADR 0384 regressions: an expired ChatGPT sign-in nothing renews is never
//! sent, ends in the same recovery a 401 does, and names itself in the model
//! list. Offline: a loopback server counts POSTs, records carry fixed expiries
//! (and a future `earliest_refresh_at` where a refresh token remains, so no
//! renewal is ever attempted), and nothing opens a browser.

const std = @import("std");
const Io = std.Io;
const Agent = @import("agent.zig").Agent;
const Provider = @import("provider.zig").Provider;
const chatgpt = @import("oauth_chatgpt.zig");
const credential_store = @import("credential_store.zig");
const quota = @import("agent_request_quota.zig");
const transport = @import("http_client_integration_tests.zig");

const far: i64 = 4102444800;

fn record(expires_at: i64, refresh: []const u8, refresh_error: []const u8) chatgpt.Record {
    return .{
        .email = "you@example.com",
        .subject = "user-1",
        .client_id = "oaiapp_x",
        .access = "tok-1",
        .refresh = refresh,
        .expires_at = expires_at,
        // With a refresh token left, no renewal may run in a test: OpenAI
        // refuses one before this time, so graff does not try.
        .earliest_refresh_at = if (refresh.len > 0) far else 0,
        .refresh_error = refresh_error,
        .scopes = &.{chatgpt.plan_scope},
    };
}

const dead = record(1, "", "2026-01-01T00:00:00Z invalid_grant: ");
const unrenewed = record(1, "ref-1", "");
const live = record(far, "ref-1", "");

const Home = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    path: []const u8 = "",

    fn init(self: *Home) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        try self.tmp.dir.createDir(io, ".graff", credential_store.private_dir);
        try self.tmp.dir.createDir(io, ".graff/credentials", credential_store.private_dir);
        self.path = self.buf[0..try self.tmp.dir.realPath(io, &self.buf)];
    }

    fn save(self: *Home, arena: std.mem.Allocator, r: chatgpt.Record) !void {
        try credential_store.replaceFile(std.testing.io, self.tmp.dir, ".graff/credentials/chatgpt-new.json", try chatgpt.serializeRecord(arena, r, "now"), credential_store.private_file);
    }
};

fn seat(url: []const u8) Provider {
    return .{ .id = "chatgpt-new", .kind = .openai, .auth = .bearer, .url = url, .api_key = "tok-1", .model = "gpt-6.1-sol", .context = 500_000, .source = .login };
}

fn agentFor(arena: std.mem.Allocator, client: *std.http.Client, provider: Provider, home: []const u8) Agent {
    return .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = client.io,
        .client = client,
        .provider = provider,
        .messages = std.json.Array.init(arena),
        .sub = true, // no browser: ADR 0253's sign-in is for an interactive root
        .text_only = true,
        .label = "expired-signin-fixture",
        .out = null,
        .home = home,
    };
}

fn expectSignInAgain(agent: *const Agent) !void {
    const r = agent.last_api_reauth orelse return error.TestExpectedReauth;
    try std.testing.expectEqualStrings("reauth_required", r.kind);
    try std.testing.expectEqualStrings("chatgpt-new", r.provider);
    try std.testing.expectEqualStrings("graff", r.login.?.command);
    try std.testing.expectEqualStrings("chatgpt-new", r.login.?.args[1]);
    try std.testing.expectEqual(@import("acp_protocol.zig").err_auth_required, r.rpcCode());
    try std.testing.expect(std.mem.indexOf(u8, agent.last_api_error.?, "sign in again (graff login chatgpt-new)") != null);
}

test "an expired ChatGPT sign-in is never sent: the 401 recovery, and no POST" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var home: Home = .{ .tmp = undefined };
    try home.init();
    defer home.tmp.cleanup();
    var address = try Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try Io.net.IpAddress.listen(&address, io, .{});
    defer server.deinit(io);
    var accepted: std.atomic.Value(usize) = .init(0);
    const replies = [_]transport.Reply{.{ .body = transport.chat_body }};
    var peer = try io.concurrent(transport.serveReplies, .{ io, &server, &replies, &accepted });
    defer peer.await(io);
    defer transport.releaseAccept(io, &server);
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/v1/chat/completions", .{server.socket.address.getPort()});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const cases = [_]struct { r: chatgpt.Record, text: []const u8 }{
        .{ .r = dead, .text = "ChatGPT plan (new sign-in) sign-in has expired: sign in again (graff login chatgpt-new)" },
        .{ .r = unrenewed, .text = "ChatGPT plan (new sign-in) sign-in has expired and could not be renewed just now: try again shortly, or sign in again (graff login chatgpt-new)" },
    };
    for (cases) |case| {
        try home.save(arena.allocator(), case.r);
        var agent = agentFor(arena.allocator(), &client, seat(url), home.path);
        try std.testing.expectError(error.ProviderAuthenticationFailed, agent.request(null));
        try std.testing.expectEqual(@as(usize, 0), accepted.load(.acquire));
        try expectSignInAgain(&agent);
        try std.testing.expectEqualStrings(case.text, agent.last_api_error.?);
        try std.testing.expectEqualStrings("tok-1", agent.provider.api_key);
    }

    // The same seat with a live record sends, once.
    try home.save(arena.allocator(), live);
    var agent = agentFor(arena.allocator(), &client, seat(url), home.path);
    _ = try agent.request(null);
    try std.testing.expectEqual(@as(usize, 1), accepted.load(.acquire));
    try std.testing.expect(agent.last_api_reauth == null);
}

test "a codeless 400 is the sign-in expiry only on an expired ChatGPT record" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var home: Home = .{ .tmp = undefined };
    try home.init();
    defer home.tmp.cleanup();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var agent = agentFor(arena.allocator(), &client, seat(""), home.path);

    // Expired: the route's bare 400 takes the 401 path, and says sign in again.
    try home.save(arena.allocator(), dead);
    var refreshed = false;
    try std.testing.expectError(error.ProviderAuthenticationFailed, quota.handle(&agent, "", null, "Bad Request", &refreshed));
    try std.testing.expect(refreshed); // the one refresh attempt, as for a 401 (no refresh token: no request)
    try expectSignInAgain(&agent);
    // After async tools started, the same classification and recovery.
    agent.last_api_reauth = null;
    try quota.afterToolsStarted(&agent, null, "Bad Request", "chatgpt-new api error: Bad Request");
    try expectSignInAgain(&agent);

    // Narrow: a structured code speaks for itself, even on an expired record,
    var with_code = false;
    try std.testing.expect(!try quota.handle(&agent, "invalid_request_error", "unsupported_parameter", "Bad Request", &with_code));
    try std.testing.expect(agent.last_api_reauth == null and !with_code);
    // another provider's seat is never judged by this record,
    var other = agentFor(arena.allocator(), &client, seat(""), home.path);
    other.provider.id = "codex";
    var other_refreshed = false;
    try std.testing.expect(!try quota.handle(&other, "", null, "Bad Request", &other_refreshed));
    // and on a live record a 400 stays a plain request error.
    try home.save(arena.allocator(), live);
    var fresh = false;
    try std.testing.expect(!try quota.handle(&agent, "", null, "Bad Request", &fresh));
    try std.testing.expect(agent.last_api_reauth == null and !fresh);
    agent.last_api_error = null;
    try quota.afterToolsStarted(&agent, null, "Bad Request", "chatgpt-new api error: Bad Request");
    try std.testing.expect(agent.last_api_reauth == null);
    try std.testing.expectEqualStrings("chatgpt-new api error: Bad Request", agent.last_api_error.?);
}

test "graff models: an expired sign-in's catalog fetch is not sent and says why" {
    const io = std.testing.io;
    const provider = @import("provider.zig");
    const failures = @import("catalog_failures.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var home: Home = .{ .tmp = undefined };
    try home.init();
    defer home.tmp.cleanup();
    // A regression must not reach the real endpoint: point discovery at a closed port.
    const saved = provider.g_chatgpt_url_override;
    defer provider.g_chatgpt_url_override = saved;
    provider.g_chatgpt_url_override = "http://127.0.0.1:9/v1/responses";
    defer failures.clear("chatgpt-new");

    const spec = provider.specFor("chatgpt-new").?;
    for ([_]struct { r: chatgpt.Record, says: []const u8 }{
        .{ .r = dead, .says = "chatgpt-new: live model list not refreshed, the sign-in has expired; sign in again (`graff login chatgpt`), then run `graff refresh`." },
        .{ .r = unrenewed, .says = "chatgpt-new: live model list not refreshed, the sign-in has expired and could not be renewed just now;" },
    }) |case| {
        try home.save(arena.allocator(), case.r);
        try std.testing.expect(@import("router_catalog.zig").fetch(io, std.testing.allocator, arena.allocator(), home.path, spec, "tok-1", .login) == null);
        var aw: Io.Writer.Allocating = .init(std.testing.allocator);
        defer aw.deinit();
        try failures.report(&aw.writer);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), case.says) != null);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "HTTP 400") == null);
    }
}
