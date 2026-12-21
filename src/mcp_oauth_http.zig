//! HTTP state belongs to a single MCP OAuth attempt. Only a fixed phase and
//! numeric status can reach its failure diagnostic, never a URL or payload.
const std = @import("std");
const requireHttps = @import("mcp_oauth_discovery.zig").requireHttps;
const oauth_lock = @import("oauth_lock.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Http = @This();
pub const max_response = 1024 * 1024;

pub const Phase = enum { @"resource metadata", @"authorization metadata", @"client registration", @"token exchange" };

io: Io,
gpa: Allocator,
arena: Allocator,
failure: ?struct { phase: Phase, status: std.http.Status } = null,

pub fn jsonObject(body: []const u8, arena: Allocator) !std.json.ObjectMap {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .allocate = .alloc_always });
    if (v != .object) return error.BadOAuthResponse;
    return v.object;
}

pub fn decode(self: *Http, phase: Phase, status: std.http.Status, body: []const u8) !std.json.ObjectMap {
    if (@backingInt(status) < 200 or @backingInt(status) >= 300) {
        self.failure = .{ .phase = phase, .status = status };
        return error.OAuthHttpFailure;
    }
    // A successful fallback supersedes an earlier well-known location's 404.
    self.failure = null;
    return jsonObject(body, self.arena);
}

const headers = [_]std.http.Header{.{ .name = "Accept", .value = "application/json" }};

pub fn fetchJson(self: *Http, phase: Phase, url: []const u8) !std.json.ObjectMap {
    try requireHttps(url);
    var client: std.http.Client = .{ .allocator = self.gpa, .io = self.io };
    defer client.deinit();
    const storage = try self.arena.alloc(u8, max_response);
    var writer: Io.Writer = .fixed(storage);
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &writer,
        .redirect_behavior = .unhandled,
        .extra_headers = &headers,
    });
    return self.decode(phase, res.status, writer.buffered());
}

pub fn post(self: *Http, phase: Phase, url: []const u8, payload: []const u8) !std.json.ObjectMap {
    try requireHttps(url);
    const res = try oauth_lock.fetchPostBounded(self.io, self.gpa, self.arena, .{
        .url = url,
        .payload = payload,
        .content_type = switch (phase) {
            .@"client registration" => "application/json",
            .@"token exchange" => "application/x-www-form-urlencoded",
            else => unreachable,
        },
        .extra_headers = &headers,
        .disallow_redirects = true,
        .max_bytes = max_response,
    });
    return self.decode(phase, res.status, res.body);
}

pub fn printFailure(self: *const Http, out: *Io.Writer, err: anyerror, confidential: bool) !void {
    try out.print("✗ MCP OAuth login failed: {t}", .{err});
    if (err == error.OAuthHttpFailure) {
        if (self.failure) |failure| {
            try out.print(" during {t} (HTTP {d}).", .{ failure.phase, @backingInt(failure.status) });
            if (failure.phase == .@"client registration")
                try out.writeAll(" If the server requires pre-registration, configure an OAuth client in the user-level MCP config.");
            return out.writeByte('\n');
        }
    }
    const hint = switch (err) {
        error.DynamicRegistrationUnsupported => "This server has no dynamic registration; configure a pre-registered OAuth client in the user-level MCP config.",
        error.OAuthClientSecretUnavailable => "Set the configured client-secret environment variable, then retry.",
        error.UnsupportedTokenAuthenticationMethod => if (confidential)
            "The server does not advertise client_secret_post for the configured OAuth client. Check the server's supported authentication methods."
        else
            "The server does not advertise public-client authentication (none). If it supports client_secret_post, configure a pre-registered OAuth client with clientSecretEnv in the user-level MCP config.",
        else => "Check the server URL, OAuth client pins, and authorization-server metadata, then try again.",
    };
    try out.print(". {s}\n", .{hint});
}
