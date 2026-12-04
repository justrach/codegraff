//! OAuth 2.1 support for remote MCP servers.  This is deliberately a leaf
//! module: callers supply all allocators, I/O, and the user's home directory.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const discovery = @import("mcp_oauth_discovery.zig");
const credential_store = @import("credential_store.zig");
const oauth_lock = @import("oauth_lock.zig");
const callback = @import("oauth_callback.zig");
const configured_client = @import("mcp_oauth_client.zig");
pub const ClientConfig = configured_client.Config;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const max_response = 1024 * 1024;
const redirect_uri = "http://127.0.0.1:1456/callback";
const smolify_resource = "https://app.smol.ly/mcp";
const smolify_read_scopes = "profile email offline_access projects:read docs:read";

pub const EndpointSet = struct {
    issuer: []const u8,
    authorization: []const u8,
    token: []const u8,
    registration: []const u8 = "",
    scope: []const u8 = "",
    /// RFC 8707 resource indicator the server advertised; "" = the transport URL.
    audience: []const u8 = "",
};

pub const ClientInfo = struct {
    id: []const u8,
    secret: []const u8 = "",
};

pub const TokenSet = struct {
    access: []const u8,
    refresh: []const u8 = "",
    expires_at_ms: i64,
};

const requireHttps = discovery.requireHttps;

fn writePercentEncoded(w: *Io.Writer, value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try w.writeByte(c);
        } else {
            try w.writeAll(&.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }
}

pub fn formEncode(arena: Allocator, fields: []const struct { []const u8, []const u8 }) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    for (fields, 0..) |field, i| {
        if (i != 0) try aw.writer.writeByte('&');
        try writePercentEncoded(&aw.writer, field[0]);
        try aw.writer.writeByte('=');
        try writePercentEncoded(&aw.writer, field[1]);
    }
    return aw.writer.buffered();
}

fn jsonObject(body: []const u8, arena: Allocator) !std.json.ObjectMap {
    const v = try std.json.parseFromSliceLeaky(Value, arena, body, .{ .allocate = .alloc_always });
    if (v != .object) return error.BadOAuthResponse;
    return v.object;
}

fn stringField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = obj.get(name) orelse return null;
    return if (v == .string) v.string else null;
}

fn integerField(obj: std.json.ObjectMap, name: []const u8) ?i64 {
    const v = obj.get(name) orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn supportedScopes(arena: Allocator, metadata: std.json.ObjectMap) ![]const u8 {
    const scopes = metadata.get("scopes_supported") orelse return "";
    if (scopes != .array) return error.BadOAuthResponse;
    var aw: Io.Writer.Allocating = .init(arena);
    for (scopes.array.items) |scope| {
        if (scope != .string) return error.BadOAuthResponse;
        if (aw.writer.buffered().len != 0) try aw.writer.writeByte(' ');
        try aw.writer.writeAll(scope.string);
    }
    return aw.writer.buffered();
}

fn fetchJson(io: Io, gpa: Allocator, arena: Allocator, url: []const u8) !std.json.ObjectMap {
    try requireHttps(url);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const storage = try arena.alloc(u8, max_response);
    var writer: Io.Writer = .fixed(storage);
    const headers = [_]std.http.Header{.{ .name = "Accept", .value = "application/json" }};
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &writer,
        .redirect_behavior = .not_allowed,
        .extra_headers = &headers,
    });
    if (@backingInt(res.status) < 200 or @backingInt(res.status) >= 300) return error.OAuthHttpFailure;
    return jsonObject(writer.buffered(), arena);
}

fn postWithType(io: Io, gpa: Allocator, arena: Allocator, url: []const u8, content_type: []const u8, payload: []const u8) !std.json.ObjectMap {
    try requireHttps(url);
    const headers = [_]std.http.Header{.{ .name = "Accept", .value = "application/json" }};
    const res = try oauth_lock.fetchPostBounded(io, gpa, arena, .{
        .url = url,
        .payload = payload,
        .content_type = content_type,
        .extra_headers = &headers,
        .disallow_redirects = true,
        .max_bytes = max_response,
    });
    if (@backingInt(res.status) < 200 or @backingInt(res.status) >= 300) return error.OAuthHttpFailure;
    return jsonObject(res.body, arena);
}

fn postJson(io: Io, gpa: Allocator, arena: Allocator, url: []const u8, payload: []const u8) !std.json.ObjectMap {
    return postWithType(io, gpa, arena, url, "application/json", payload);
}

fn postForm(io: Io, gpa: Allocator, arena: Allocator, url: []const u8, payload: []const u8) !std.json.ObjectMap {
    return postWithType(io, gpa, arena, url, "application/x-www-form-urlencoded", payload);
}

fn authorizationEndpoints(io: Io, gpa: Allocator, arena: Allocator, issuer: []const u8, metadata_url: []const u8, config: ?configured_client.Config) !EndpointSet {
    const metadata = try fetchJson(io, gpa, arena, metadata_url);
    const advertised_issuer = stringField(metadata, "issuer") orelse return error.AuthorizationServerMismatch;
    if (!std.mem.eql(u8, advertised_issuer, issuer)) return error.AuthorizationServerMismatch;
    if (!discovery.supportsS256(metadata)) return error.PkceS256Unsupported;

    const authorization = stringField(metadata, "authorization_endpoint") orelse return error.BadOAuthResponse;
    const token = stringField(metadata, "token_endpoint") orelse return error.BadOAuthResponse;
    const registration = stringField(metadata, "registration_endpoint") orelse "";
    try requireHttps(authorization);
    try requireHttps(token);
    if (registration.len != 0) try requireHttps(registration);
    if (config) |client| try configured_client.validateMetadata(client, issuer, token, metadata.get("token_endpoint_auth_methods_supported"));
    return .{
        .issuer = issuer,
        .authorization = authorization,
        .token = token,
        .registration = registration,
        .scope = try supportedScopes(arena, metadata),
    };
}

fn isClientPinFailure(err: anyerror) bool {
    return switch (err) {
        error.AuthorizationServerMismatch, error.OAuthTokenEndpointMismatch, error.UnsupportedTokenAuthenticationMethod => true,
        else => false,
    };
}

fn discover(io: Io, gpa: Allocator, arena: Allocator, resource_url: []const u8, config: ?configured_client.Config) !EndpointSet {
    // RFC 9728 challenges are authoritative hints and must be obtained before
    // attempting either protected-resource well-known location.
    const challenge = try discovery.probe(io, gpa, arena, resource_url);
    const resource_metadata = if (challenge.resource_metadata) |url|
        try fetchJson(io, gpa, arena, url)
    else
        fetchJson(io, gpa, arena, try discovery.protectedMetadataUrl(arena, resource_url)) catch
            try fetchJson(io, gpa, arena, try discovery.rootProtectedMetadataUrl(arena, resource_url));
    const audience = try discovery.boundResource(stringField(resource_metadata, "resource"), resource_url);

    const servers = resource_metadata.get("authorization_servers") orelse return error.MissingAuthorizationServer;
    if (servers != .array or servers.array.items.len == 0) return error.MissingAuthorizationServer;
    var issuer: ?[]const u8 = null;
    for (servers.array.items) |server| {
        if (server != .string) continue;
        requireHttps(server.string) catch continue;
        if (config) |client| {
            if (!std.mem.eql(u8, client.issuer, server.string)) continue;
        }
        issuer = server.string;
        break;
    }
    const selected = issuer orelse return if (config != null) error.AuthorizationServerMismatch else error.InsecureOAuthEndpoint;

    // A document that was read and has no registration endpoint is the answer;
    // the other locations would only replace it with their own fetch error.
    var endpoints = authorizationEndpoints(io, gpa, arena, selected, try discovery.authorizationMetadataUrl(arena, selected), config) catch |first| fallback: {
        if (config != null and isClientPinFailure(first)) return first;
        break :fallback authorizationEndpoints(io, gpa, arena, selected, try discovery.oidcInsertedMetadataUrl(arena, selected), config) catch |second| {
            if (config != null and isClientPinFailure(second)) return second;
            break :fallback try authorizationEndpoints(io, gpa, arena, selected, try discovery.oidcAppendedMetadataUrl(arena, selected), config);
        };
    };
    var scope = discovery.preferredScope(
        challenge.scope,
        try supportedScopes(arena, resource_metadata),
        endpoints.scope,
    );
    // Core Smolify remains read-only. An explicit challenge is authoritative,
    // but fail closed if it requests permissions outside the pinned allowlist.
    if (std.mem.eql(u8, resource_url, smolify_resource)) {
        if (challenge.scope) |challenged| {
            if (challenged.len == 0) {
                scope = smolify_read_scopes;
            } else if (!discovery.scopeSubsetOf(challenged, smolify_read_scopes)) {
                return error.SmolifyScopeNotReadOnly;
            }
        } else {
            scope = smolify_read_scopes;
        }
    }
    if (config) |client| {
        const advertised_scopes = try supportedScopes(arena, resource_metadata);
        if (!configured_client.validateScope(client.scope, advertised_scopes)) return error.OAuthScopeNotSupported;
        if (std.mem.eql(u8, resource_url, smolify_resource) and !configured_client.validateScope(client.scope, smolify_read_scopes)) return error.SmolifyScopeNotReadOnly;
        scope = client.scope;
    }
    endpoints.scope = scope;
    endpoints.audience = audience;
    return endpoints;
}

fn registerClient(io: Io, gpa: Allocator, arena: Allocator, endpoint: []const u8, server_name: []const u8) !ClientInfo {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "client_name", .{ .string = server_name });
    try obj.put(arena, "token_endpoint_auth_method", .{ .string = "none" });
    var redirects = std.json.Array.init(arena);
    try redirects.append(.{ .string = redirect_uri });
    try obj.put(arena, "redirect_uris", .{ .array = redirects });
    var grants = std.json.Array.init(arena);
    try grants.append(.{ .string = "authorization_code" });
    try grants.append(.{ .string = "refresh_token" });
    try obj.put(arena, "grant_types", .{ .array = grants });
    var responses = std.json.Array.init(arena);
    try responses.append(.{ .string = "code" });
    try obj.put(arena, "response_types", .{ .array = responses });
    var aw: Io.Writer.Allocating = .init(arena);
    var stringify: std.json.Stringify = .{ .writer = &aw.writer };
    try stringify.write(Value{ .object = obj });
    const response = try postJson(io, gpa, arena, endpoint, aw.writer.buffered());
    return .{
        .id = stringField(response, "client_id") orelse return error.BadOAuthResponse,
        .secret = stringField(response, "client_secret") orelse "",
    };
}

fn b64url(arena: Allocator, bytes: []const u8) ![]const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const result = try arena.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(result, bytes);
}

pub fn browserEnvironment(gpa: Allocator, source: *const std.process.Environ.Map, secret_env: ?[]const u8) !std.process.Environ.Map {
    var sanitized = std.process.Environ.Map.init(gpa);
    errdefer sanitized.deinit();
    for (source.keys(), source.values()) |key, value| {
        if (secret_env != null and std.ascii.eqlIgnoreCase(key, secret_env.?)) continue;
        try sanitized.put(key, value);
    }
    return sanitized;
}

fn openBrowser(io: Io, gpa: Allocator, url: []const u8, environ_map: ?*const std.process.Environ.Map, secret_env: ?[]const u8) void {
    const argv: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ "open", url }
    else if (builtin.os.tag == .windows)
        // Avoid cmd.exe: OAuth URLs contain '&', and passing discovered URLs
        // through a shell would both truncate them and permit injection.
        &.{ "rundll32.exe", "url.dll,FileProtocolHandler", url }
    else
        &.{ "xdg-open", url };
    if (environ_map) |source| {
        var sanitized = browserEnvironment(gpa, source, secret_env) catch return;
        defer sanitized.deinit();
        var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .environ_map = &sanitized }) catch return;
        _ = child.wait(io) catch {};
        return;
    }
    if (secret_env != null) return;
    var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
    _ = child.wait(io) catch {};
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn percentDecode(arena: Allocator, encoded: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, encoded.len);
    var src: usize = 0;
    var dst: usize = 0;
    while (src < encoded.len) {
        if (encoded[src] == '%') {
            if (src + 2 >= encoded.len) return error.BadOAuthResponse;
            const hi = hexNibble(encoded[src + 1]) orelse return error.BadOAuthResponse;
            const lo = hexNibble(encoded[src + 2]) orelse return error.BadOAuthResponse;
            out[dst] = (hi << 4) | lo;
            src += 3;
        } else {
            out[dst] = if (encoded[src] == '+') ' ' else encoded[src];
            src += 1;
        }
        dst += 1;
    }
    return out[0..dst];
}

fn queryParam(arena: Allocator, request_line: []const u8, name: []const u8) !?[]const u8 {
    const target_start = std.mem.indexOfScalar(u8, request_line, ' ') orelse return error.BadOAuthResponse;
    const target_tail = request_line[target_start + 1 ..];
    const target_end = std.mem.indexOfScalar(u8, target_tail, ' ') orelse return error.BadOAuthResponse;
    const target = target_tail[0..target_end];
    const qmark = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var pairs = std.mem.splitScalar(u8, target[qmark + 1 ..], '&');
    while (pairs.next()) |pair| {
        const equal = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..equal], name)) return try percentDecode(arena, pair[equal + 1 ..]);
    }
    return null;
}

pub fn tokenFromResponse(obj: std.json.ObjectMap, io: Io) !TokenSet {
    if (obj.get("ok")) |ok| if (ok == .bool and !ok.bool) return error.OAuthTokenRejected;
    const access = stringField(obj, "access_token") orelse return error.BadOAuthResponse;
    const now = util.unixMs(io);
    const expires_at = if (integerField(obj, "expires_in")) |expires_in|
        if (expires_in <= 0)
            now
        else if (expires_in > @divTrunc(std.math.maxInt(i64) - now, 1000))
            std.math.maxInt(i64)
        else
            now + expires_in * 1000
    else
        std.math.maxInt(i64);
    return .{
        .access = access,
        .refresh = stringField(obj, "refresh_token") orelse "",
        .expires_at_ms = expires_at,
    };
}

pub fn credentialPath(arena: Allocator, home: []const u8, resource_url: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(resource_url, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(arena, "{s}/.simple-harness-mcp/{s}.json", .{ home, &hex });
}

/// Whether a sign-in for `resource_url` is stored (`graff mcp status`; no
/// network, no refresh).
pub fn hasCredentials(io: Io, arena: Allocator, home: []const u8, resource_url: []const u8) bool {
    if (home.len == 0) return false;
    const path = credentialPath(arena, home, resource_url) catch return false;
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn secureWindowsCredentials(io: Io, dir: []const u8, path: []const u8) !void {
    // Zig 0.16 does not implement chmod on Windows. Remove inherited ACLs and
    // grant full control only to the file owner, using a fixed SID and a
    // hash-only basename so no shell or user-controlled command text is used.
    const argv: []const []const u8 = &.{ "icacls.exe", std.fs.path.basename(path), "/inheritance:r", "/grant:r", "*S-1-3-4:F" };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.CredentialPermissionsFailed;
}

pub fn writeCredentials(io: Io, arena: Allocator, home: []const u8, resource_url: []const u8, endpoints: EndpointSet, client: ClientInfo, tokens: TokenSet) !void {
    const dir = try std.fmt.allocPrint(arena, "{s}/.simple-harness-mcp", .{home});
    Io.Dir.cwd().createDir(io, dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const path = try credentialPath(arena, home, resource_url);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "resource", .{ .string = resource_url });
    try obj.put(arena, "audience", .{ .string = endpoints.audience });
    try obj.put(arena, "issuer", .{ .string = endpoints.issuer });
    try obj.put(arena, "authorization_endpoint", .{ .string = endpoints.authorization });
    try obj.put(arena, "token_endpoint", .{ .string = endpoints.token });
    try obj.put(arena, "registration_endpoint", .{ .string = endpoints.registration });
    try obj.put(arena, "scope", .{ .string = endpoints.scope });
    try obj.put(arena, "client_id", .{ .string = client.id });
    try obj.put(arena, "client_secret", .{ .string = client.secret });
    try obj.put(arena, "access_token", .{ .string = tokens.access });
    try obj.put(arena, "refresh_token", .{ .string = tokens.refresh });
    try obj.put(arena, "expires_at_ms", .{ .integer = tokens.expires_at_ms });
    var aw: Io.Writer.Allocating = .init(arena);
    var stringify: std.json.Stringify = .{ .writer = &aw.writer };
    try stringify.write(Value{ .object = obj });
    const user_only: Io.Dir.Permissions = @fromBackingInt(@intCast(0o600));
    // Atomic: this file is the only copy of the client_secret + refresh token,
    // so a truncate-in-place that dies mid-write logs the user out of the MCP
    // server with nothing left to recover from.
    try credential_store.replaceFile(io, Io.Dir.cwd(), path, aw.writer.buffered(), user_only);
    if (builtin.os.tag == .windows)
        try secureWindowsCredentials(io, dir, path)
    else
        try Io.Dir.cwd().setFilePermissions(io, path, user_only, .{});
}

fn loginInner(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, server_name: []const u8, resource_url: []const u8, out: *Io.Writer, config: ?configured_client.Config, client_secret: []const u8, environ_map: ?*const std.process.Environ.Map) !void {
    try requireHttps(resource_url);
    try out.print("Discovering OAuth configuration for {s}…\n", .{resource_url});
    try out.flush();
    var endpoints = try discover(io, gpa, arena, resource_url, config);
    const client = if (config) |configured| blk: {
        if (configured.client_secret_env != null and client_secret.len == 0) return error.OAuthClientSecretUnavailable;
        if (configured.client_secret_env == null and client_secret.len != 0) return error.InvalidOAuthClientConfig;
        break :blk ClientInfo{ .id = configured.client_id, .secret = client_secret };
    } else blk: {
        if (try configured_client.useDynamicRegistration(false, endpoints.registration)) {
            try out.print("Registering {s} with {s}…\n", .{ server_name, endpoints.issuer });
            try out.flush();
            break :blk try registerClient(io, gpa, arena, endpoints.registration, server_name);
        }
        unreachable;
    };
    if (config) |configured| {
        endpoints.scope = configured.scope;
    }

    var verifier_bytes: [48]u8 = undefined;
    io.random(&verifier_bytes);
    const verifier = try b64url(arena, &verifier_bytes);
    var challenge_bytes: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &challenge_bytes, .{});
    const challenge = try b64url(arena, &challenge_bytes);
    var state_bytes: [24]u8 = undefined;
    io.random(&state_bytes);
    const state = try b64url(arena, &state_bytes);

    var authorization_fields: std.ArrayList(struct { []const u8, []const u8 }) = .empty;
    try authorization_fields.append(arena, .{ "response_type", "code" });
    try authorization_fields.append(arena, .{ "client_id", client.id });
    const configured_redirect = if (config) |configured| configured.redirect_uri else redirect_uri;
    try authorization_fields.append(arena, .{ "redirect_uri", configured_redirect });
    try authorization_fields.append(arena, .{ "code_challenge", challenge });
    try authorization_fields.append(arena, .{ "code_challenge_method", "S256" });
    try authorization_fields.append(arena, .{ "state", state });
    if (endpoints.scope.len != 0) try authorization_fields.append(arena, .{ "scope", endpoints.scope });
    try authorization_fields.append(arena, .{ "resource", endpoints.audience });
    const query = try formEncode(arena, authorization_fields.items);
    const authorization_url = try std.fmt.allocPrint(arena, "{s}{c}{s}", .{
        endpoints.authorization,
        @as(u8, if (std.mem.indexOfScalar(u8, endpoints.authorization, '?') == null) '?' else '&'),
        query,
    });

    var listener = try callback.listen(io, 1456);
    defer listener.deinit(io);
    try out.print("\nOpen this URL to authorize (the browser should open automatically):\n\n{s}\n\nWaiting for the callback on {s} …\n", .{ authorization_url, configured_redirect });
    try out.flush();
    // GRAFF_NO_BROWSER: a client (the fullscreen TUI) opens the printed URL itself.
    if (!@import("main.zig").g_no_browser) openBrowser(io, gpa, authorization_url, environ_map, if (config) |configured| configured.client_secret_env else null);

    // Only this attempt's redirect (its state) ends the wait.
    var read_buffer: [16 * 1024]u8 = undefined;
    const cb = try callback.wait(io, &listener, "/callback", state, &read_buffer);
    defer cb.stream.close(io);
    const code = try queryParam(arena, cb.line, "code") orelse {
        callback.answer(io, cb.stream, "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nOAuth authorization failed. Return to the CLI.\n");
        const description = try queryParam(arena, cb.line, "error_description") orelse
            try queryParam(arena, cb.line, "error") orelse "authorization server returned no code";
        try out.print("OAuth authorization failed: {s}\n", .{description});
        try out.flush();
        return error.AuthorizationDenied;
    };
    callback.answer(io, cb.stream, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\n\r\nMCP authorization complete. You can close this tab.\n");

    var fields = [_]struct { []const u8, []const u8 }{
        .{ "grant_type", "authorization_code" },
        .{ "client_id", client.id },
        .{ "code", code },
        .{ "redirect_uri", configured_redirect },
        .{ "code_verifier", verifier },
        .{ "resource", endpoints.audience },
        .{ "client_secret", client.secret },
    };
    const field_count: usize = if (client.secret.len == 0) fields.len - 1 else fields.len;
    const response = try postForm(io, gpa, arena, endpoints.token, try formEncode(arena, fields[0..field_count]));
    const tokens = try tokenFromResponse(response, io);
    try writeCredentials(io, arena, home, resource_url, endpoints, client, tokens);
    try out.print("✓ {s} authorized; credentials saved to {s}\n", .{ server_name, try credentialPath(arena, home, resource_url) });
    try out.flush();
}

/// Discover, register (or use the explicitly configured client), and run OAuth.
pub fn login(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, server_name: []const u8, resource_url: []const u8) !void {
    return loginWithClient(io, gpa, arena, home, server_name, resource_url, null, "", null);
}

pub fn loginWithClient(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, server_name: []const u8, resource_url: []const u8, config: ?configured_client.Config, client_secret: []const u8, environ_map: ?*const std.process.Environ.Map) !void {
    if (home.len == 0) return error.HomeDirectoryUnavailable;
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    loginInner(io, gpa, arena, home, server_name, resource_url, &stdout.interface, config, client_secret, environ_map) catch |err| {
        const hint = if (err == error.DynamicRegistrationUnsupported) "This server has no dynamic registration; configure a pre-registered OAuth client in the user-level MCP config." else if (err == error.OAuthClientSecretUnavailable) "Set the configured client-secret environment variable, then retry." else "Check the server URL, OAuth client pins, and authorization-server metadata, then try again.";
        try stdout.interface.print("✗ MCP OAuth login failed: {t}. {s}\n", .{ err, hint });
        try stdout.interface.flush();
        return err;
    };
}

var refresh_mutex: Io.Mutex = .init;

const Stored = struct { endpoints: EndpointSet, client: ClientInfo, tokens: TokenSet };

fn readStored(io: Io, arena: Allocator, path: []const u8, resource_url: []const u8) ?Stored {
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_response)) catch return null;
    const obj = jsonObject(data, arena) catch return null;
    const stored_resource = stringField(obj, "resource") orelse return null;
    if (!std.mem.eql(u8, stored_resource, resource_url)) return null;
    const access = stringField(obj, "access_token") orelse return null;
    const expires_at = integerField(obj, "expires_at_ms") orelse return null;
    const refresh = stringField(obj, "refresh_token") orelse "";
    const token_ep = stringField(obj, "token_endpoint") orelse "";
    return .{
        .endpoints = .{
            .issuer = stringField(obj, "issuer") orelse "",
            .authorization = stringField(obj, "authorization_endpoint") orelse "",
            .token = token_ep,
            .registration = stringField(obj, "registration_endpoint") orelse "",
            .scope = stringField(obj, "scope") orelse "",
            .audience = stringField(obj, "audience") orelse "",
        },
        .client = .{
            .id = stringField(obj, "client_id") orelse "",
            .secret = stringField(obj, "client_secret") orelse "",
        },
        .tokens = .{ .access = access, .refresh = refresh, .expires_at_ms = expires_at },
    };
}

/// Load a resource's persisted access token.  Tokens within one minute of
/// expiry are refreshed first; any malformed, insecure, or failed credential
/// set is treated as unavailable.
pub fn loadAccessToken(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, resource_url: []const u8) ?[]const u8 {
    return loadAccessTokenWithPost(io, gpa, arena, home, resource_url, postForm);
}

pub fn loadAccessTokenWithPost(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, resource_url: []const u8, post_fn: @import("oauth_helpers.zig").PostFn) ?[]const u8 {
    if (home.len == 0) return null;
    requireHttps(resource_url) catch return null;
    const path = credentialPath(arena, home, resource_url) catch return null;
    const initial = readStored(io, arena, path, resource_url) orelse return null;
    if (initial.tokens.expires_at_ms > util.unixMs(io) + 60_000) return initial.tokens.access;
    if (initial.tokens.refresh.len == 0 or initial.client.id.len == 0) return null;
    requireHttps(initial.endpoints.token) catch return null;

    const guard = oauth_lock.acquire(io, arena, &refresh_mutex, path) orelse
        return if (initial.tokens.expires_at_ms > util.unixMs(io)) initial.tokens.access else null;
    defer guard.release();

    const cur = readStored(io, arena, path, resource_url) orelse return null;
    const now_ms = util.unixMs(io);
    if (cur.tokens.expires_at_ms > now_ms + 60_000) return cur.tokens.access;
    if ((!std.mem.eql(u8, cur.tokens.access, initial.tokens.access) or !std.mem.eql(u8, cur.tokens.refresh, initial.tokens.refresh)) and cur.tokens.expires_at_ms > now_ms)
        return cur.tokens.access;
    if (cur.tokens.refresh.len == 0 or cur.client.id.len == 0) return null;
    requireHttps(cur.endpoints.token) catch return null;

    const fields = [_]struct { []const u8, []const u8 }{
        .{ "grant_type", "refresh_token" },
        .{ "client_id", cur.client.id },
        .{ "refresh_token", cur.tokens.refresh },
        .{ "resource", if (cur.endpoints.audience.len != 0) cur.endpoints.audience else resource_url },
        .{ "client_secret", cur.client.secret },
    };
    const field_count: usize = if (cur.client.secret.len == 0) fields.len - 1 else fields.len;
    const encoded = formEncode(arena, fields[0..field_count]) catch return null;
    const shield = oauth_lock.CancelShield.enter(io);
    defer shield.leave();
    const response = post_fn(io, gpa, arena, cur.endpoints.token, encoded) catch return null;
    var tokens = tokenFromResponse(response, io) catch return null;
    if (tokens.refresh.len == 0) tokens.refresh = cur.tokens.refresh;
    writeCredentials(io, arena, home, resource_url, cur.endpoints, cur.client, tokens) catch {
        writeCredentials(io, arena, home, resource_url, cur.endpoints, cur.client, tokens) catch |err| {
            @import("oauth_helpers.zig").persist_error = @errorName(err);
        };
    };
    return tokens.access;
}
