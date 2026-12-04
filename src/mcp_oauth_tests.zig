const std = @import("std");
const oauth = @import("mcp_oauth.zig");

const Io = std.Io;

fn jsonObject(body: []const u8, arena: std.mem.Allocator) !std.json.ObjectMap {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .allocate = .alloc_always });
    if (value != .object) return error.BadOAuthResponse;
    return value.object;
}

test "MCP OAuth form encoding uses RFC 3986 percent encoding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const encoded = try oauth.formEncode(arena_state.allocator(), &.{
        .{ "plain", "AZaz09-._~" },
        .{ "space + slash", "a b+c/d" },
    });
    try std.testing.expectEqualStrings("plain=AZaz09-._~&space%20%2B%20slash=a%20b%2Bc%2Fd", encoded);
}

test "MCP OAuth supported scopes are joined for authorization requests" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const metadata = try jsonObject("{\"scopes_supported\":[\"openid\",\"docs:read\",\"offline_access\"]}", arena);
    try std.testing.expectEqualStrings("openid docs:read offline_access", try oauth.supportedScopes(arena, metadata));
}

test "MCP OAuth credentials are private and atomically replaced" {
    if (@import("builtin").os.tag == .windows) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const resource = "https://mcp.example/api";
    const endpoints: oauth.EndpointSet = .{ .issuer = "https://idp.example", .authorization = "https://idp.example/a", .token = "https://idp.example/t", .registration = "https://idp.example/r" };

    try oauth.writeCredentials(io, arena, home, resource, endpoints, .{ .id = "c1", .secret = "s1" }, .{ .access = "a1", .refresh = "refresh-1", .expires_at_ms = 1 });
    const path = try oauth.credentialPath(arena, home, resource);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try Io.Dir.cwd().statFile(io, path, .{})).permissions.toMode() & 0o777);
    const first = try Io.Dir.cwd().openFile(io, path, .{});
    defer first.close(io);
    try oauth.writeCredentials(io, arena, home, resource, endpoints, .{ .id = "c2", .secret = "s2" }, .{ .access = "a2", .refresh = "refresh-2", .expires_at_ms = 2 });
    var read_buffer: [512]u8 = undefined;
    var reader = first.reader(io, &read_buffer);
    const kept = try reader.interface.allocRemaining(arena, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, kept, "refresh-1") != null);
    const current = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, current, "refresh-2") != null);
}

test "MCP OAuth rejects provider error responses without echoing their body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const obj = try jsonObject("{\"ok\":false,\"error\":\"invalid_client\"}", arena_state.allocator());
    try std.testing.expectError(error.OAuthTokenRejected, oauth.tokenFromResponse(obj, std.testing.io));
}

test "MCP OAuth browser environment omits the configured client secret" {
    var source = std.process.Environ.Map.init(std.testing.allocator);
    defer source.deinit();
    try source.put("PATH", "/bin");
    try source.put("GRAFF_CLIENT_SECRET", "never-inherit");
    var sanitized = try oauth.browserEnvironment(std.testing.allocator, &source, "graff_client_secret");
    defer sanitized.deinit();
    try std.testing.expectEqualStrings("/bin", sanitized.get("PATH").?);
    try std.testing.expect(sanitized.get("GRAFF_CLIENT_SECRET") == null);
}

test "MCP OAuth credential path is stable and resource-specific" {
    const path = try oauth.credentialPath(std.testing.allocator, "/home/alice", "https://mcp.example/api");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/home/alice/.simple-harness-mcp/d48481de503249e9a60247e669c522a432c2685e9af626d9d7e15794ab8f092e.json", path);
}
