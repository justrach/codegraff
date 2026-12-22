//! Strict parsing for an explicitly configured, device-local OAuth client.
const std = @import("std");
const discovery = @import("mcp_oauth_discovery.zig");

pub const Config = struct {
    client_id: []const u8,
    issuer: []const u8,
    token_endpoint: []const u8,
    client_secret_env: ?[]const u8 = null,
    redirect_uri: []const u8 = "http://127.0.0.1:1456/callback",
    scope: []const u8 = "",
};

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn validEnvName(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

pub fn parse(value: std.json.Value) !Config {
    if (value != .object) return error.InvalidOAuthClientConfig;
    const obj = value.object;
    if (obj.get("clientSecret") != null or obj.get("client_secret") != null) return error.LiteralClientSecretForbidden;
    var fields = obj.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        if (!std.mem.eql(u8, key, "clientId") and !std.mem.eql(u8, key, "issuer") and
            !std.mem.eql(u8, key, "tokenEndpoint") and !std.mem.eql(u8, key, "clientSecretEnv") and
            !std.mem.eql(u8, key, "redirectUri") and !std.mem.eql(u8, key, "scope")) return error.InvalidOAuthClientConfig;
    }
    const client_id = stringField(obj, "clientId") orelse return error.MissingOAuthClientId;
    const issuer = stringField(obj, "issuer") orelse return error.MissingOAuthIssuer;
    const token_endpoint = stringField(obj, "tokenEndpoint") orelse return error.MissingOAuthTokenEndpoint;
    if (client_id.len == 0) return error.MissingOAuthClientId;
    try discovery.requireHttps(issuer);
    try discovery.requireHttps(token_endpoint);
    const secret_env = stringField(obj, "clientSecretEnv");
    if (obj.get("clientSecretEnv") != null and secret_env == null) return error.InvalidOAuthClientConfig;
    if (secret_env) |name| if (!validEnvName(name)) return error.InvalidOAuthClientConfig;
    const redirect = stringField(obj, "redirectUri") orelse if (obj.get("redirectUri") == null) "http://127.0.0.1:1456/callback" else return error.InvalidOAuthClientConfig;
    if (!std.mem.eql(u8, redirect, "http://127.0.0.1:1456/callback") and
        !std.mem.eql(u8, redirect, "http://localhost:1456/callback")) return error.InvalidOAuthRedirect;
    const scope = stringField(obj, "scope") orelse "";
    if (obj.get("scope") != null and stringField(obj, "scope") == null) return error.InvalidOAuthClientConfig;
    if (scope.len > 0 and (scope[0] == ' ' or scope[scope.len - 1] == ' ' or std.mem.indexOf(u8, scope, "  ") != null)) return error.InvalidOAuthClientConfig;
    return .{ .client_id = client_id, .issuer = issuer, .token_endpoint = token_endpoint, .client_secret_env = secret_env, .redirect_uri = redirect, .scope = scope };
}

/// Dynamic registration requests a public client (`none`). Only a pinned,
/// pre-registered client with a secret can use `client_secret_post`.
pub fn validateMetadata(config: ?Config, issuer: []const u8, token_endpoint: []const u8, methods: ?std.json.Value) !void {
    if (config) |client| {
        if (!std.mem.eql(u8, client.issuer, issuer)) return error.AuthorizationServerMismatch;
        if (!std.mem.eql(u8, client.token_endpoint, token_endpoint)) return error.OAuthTokenEndpointMismatch;
    }
    const advertised = methods orelse return;
    if (advertised != .array) return error.BadOAuthResponse;
    const expected = if (config != null and config.?.client_secret_env != null) "client_secret_post" else "none";
    var found = false;
    for (advertised.array.items) |method| {
        if (method != .string) return error.BadOAuthResponse;
        if (std.mem.eql(u8, method.string, expected)) found = true;
    }
    if (!found) return error.UnsupportedTokenAuthenticationMethod;
}

pub fn useDynamicRegistration(configured: bool, registration_endpoint: []const u8) !bool {
    if (configured) return false;
    if (registration_endpoint.len == 0) return error.DynamicRegistrationUnsupported;
    return true;
}

pub fn validateScope(requested: []const u8, supported: []const u8) bool {
    if (requested.len == 0 or supported.len == 0) return true;
    var tokens = std.mem.tokenizeScalar(u8, requested, ' ');
    while (tokens.next()) |token| {
        var allowed = std.mem.tokenizeScalar(u8, supported, ' ');
        var found = false;
        while (allowed.next()) |candidate| if (std.mem.eql(u8, token, candidate)) {
            found = true;
            break;
        };
        if (!found) return false;
    }
    return true;
}

test "MCP OAuth client config rejects literal secrets and unsafe redirect" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parseJson = struct {
        fn run(a: std.mem.Allocator, text: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
        }
    }.run;
    try std.testing.expectError(error.LiteralClientSecretForbidden, parse(try parseJson(arena, "{\"clientId\":\"id\",\"issuer\":\"https://id.example\",\"tokenEndpoint\":\"https://id.example/token\",\"clientSecret\":\"secret\"}")));
    try std.testing.expectError(error.InvalidOAuthRedirect, parse(try parseJson(arena, "{\"clientId\":\"id\",\"issuer\":\"https://id.example\",\"tokenEndpoint\":\"https://id.example/token\",\"redirectUri\":\"https://evil.example/cb\"}")));
    try std.testing.expectError(error.InvalidOAuthClientConfig, parse(try parseJson(arena, "{\"clientId\":\"id\",\"issuer\":\"https://id.example\",\"tokenEndpoint\":\"https://id.example/token\",\"secret\":\"hidden\"}")));
}

test "MCP OAuth configured scopes are an allowlisted subset" {
    try std.testing.expect(validateScope("channels:read users:read", "channels:read users:read chat:write"));
    try std.testing.expect(!validateScope("channels:read chat:write", "channels:read"));
}

test "MCP OAuth client pins must match discovered issuer and token endpoint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"clientId\":\"id\",\"issuer\":\"https://mcp.slack.com\",\"tokenEndpoint\":\"https://slack.com/api/oauth.v2.user.access\",\"clientSecretEnv\":\"SLACK_SECRET\"}", .{});
    const config = try parse(value);
    try std.testing.expectError(error.AuthorizationServerMismatch, validateMetadata(config, "https://other.example", config.token_endpoint, null));
    try std.testing.expectError(error.OAuthTokenEndpointMismatch, validateMetadata(config, config.issuer, "https://other.example/token", null));
    const methods = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "[\"none\"]", .{});
    try std.testing.expectError(error.UnsupportedTokenAuthenticationMethod, validateMetadata(config, config.issuer, config.token_endpoint, methods));
    const accepted = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "[\"client_secret_post\"]", .{});
    try validateMetadata(config, config.issuer, config.token_endpoint, accepted);
}

test "MCP OAuth dynamic registration respects explicit public-client support" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const confidential = try std.json.parseFromSliceLeaky(std.json.Value, arena, "[\"client_secret_post\",\"client_secret_basic\"]", .{});
    const mixed = try std.json.parseFromSliceLeaky(std.json.Value, arena, "[\"client_secret_post\",\"none\"]", .{});
    const issuer = "https://id.example";
    const endpoint = issuer ++ "/token";
    try std.testing.expectError(error.UnsupportedTokenAuthenticationMethod, validateMetadata(null, issuer, endpoint, confidential));
    try validateMetadata(null, issuer, endpoint, mixed);
    try validateMetadata(null, issuer, endpoint, null);
    try validateMetadata(.{ .issuer = issuer, .token_endpoint = endpoint, .client_id = "id", .client_secret_env = "SECRET" }, issuer, endpoint, confidential);
}

test "MCP OAuth client chooses configured registration only when DCR is absent" {
    try std.testing.expect(!(try useDynamicRegistration(true, "")));
    try std.testing.expect(try useDynamicRegistration(false, "https://issuer.example/register"));
    try std.testing.expectError(error.DynamicRegistrationUnsupported, useDynamicRegistration(false, ""));
}
