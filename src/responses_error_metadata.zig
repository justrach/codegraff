//! Attempt-local, bounded metadata for terminal Responses HTTP failures.
const std = @import("std");

pub const request_id_max: usize = 96;
pub const Outcome = enum { stream_stalled, request_rejected };

/// Only these wire statuses describe the Responses rejection envelopes handled
/// by request(); auth, quota, capacity and 5xx keep their existing paths.
pub fn captureHttpStatus(status: u16, provider_id: []const u8) bool {
    if (status < 400 or status >= 500) return false;
    if (status == 401 or status == 402 or status == 403 or status == 429) return false;
    if (status == 404 and std.mem.startsWith(u8, provider_id, "openai")) return false;
    return true;
}

/// Request IDs are diagnostic join tokens, not arbitrary provider text. Keep
/// only short printable tokens, excluding whitespace and punctuation that can
/// make a multiline or visually ambiguous diagnostic.
pub fn validRequestId(raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or raw.len > request_id_max) return null;
    for (raw) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.' and c != ':') return null;
    }
    return raw;
}

/// Symbolic error identifiers are useful in local details only when their
/// vocabulary is known; arbitrary provider-controlled codes/types are omitted.
pub fn safeCode(raw: ?[]const u8) ?[]const u8 {
    const value = raw orelse return null;
    inline for (.{
        "request_rejected",
        "invalid_request_error",
        "invalid_request",
        "bad_request",
        "invalid_value",
        "unsupported_parameter",
        "unsupported_capability",
        "unsupported_input",
        "context_length_exceeded",
        "model_not_found",
        "model_unavailable",
        "server_error",
        "service_unavailable",
        "rate_limit_exceeded",
        "insufficient_quota",
        "unauthorized",
        "authentication_error",
        "permission_error",
        "content_policy",
        "cyber_policy",
        "previous_response_not_found",
        "invalid_encrypted_content",
        "invalid_prompt",
        "subscription_sharing_usage_limit_exceeded",
        "subscription_sharing_invalid_user",
    }) |known| {
        if (std.mem.eql(u8, value, known)) return known;
    }
    return null;
}

pub fn safeType(raw: []const u8) ?[]const u8 {
    return safeCode(if (raw.len == 0) null else raw);
}

pub fn structuredRequestRejected(code: ?[]const u8, etype: []const u8) bool {
    if (std.mem.eql(u8, etype, "invalid_request_error")) return true;
    const value = code orelse return false;
    inline for (.{ "request_rejected", "invalid_request_error", "invalid_request", "bad_request", "invalid_value", "unsupported_parameter", "unsupported_capability", "unsupported_input" }) |known| {
        if (std.mem.eql(u8, value, known)) return true;
    }
    return false;
}

/// Reset for every provider send. The HTTP attempt that completes a reconnect
/// must replace (not inherit) metadata from the stalled stream.
pub const Attempt = struct {
    http_status: ?u16 = null,
    request_id_buf: [request_id_max]u8 = undefined,
    request_id_len: u8 = 0,
    ws_error_frame: bool = false,

    pub fn captureHttp(self: *Attempt, provider_id: []const u8, status: u16, header_id: ?[]const u8) void {
        self.* = .{};
        if (!captureHttpStatus(status, provider_id)) return;
        self.http_status = status;
        if (header_id) |raw| if (validRequestId(raw)) |id| {
            @memcpy(self.request_id_buf[0..id.len], id);
            self.request_id_len = @intCast(id.len);
        };
    }

    pub fn requestId(self: *const Attempt) ?[]const u8 {
        if (self.request_id_len == 0) return null;
        return self.request_id_buf[0..self.request_id_len];
    }
};

test "#2032 Responses diagnostic metadata validates request IDs and allowlists codes" {
    try std.testing.expectEqualStrings("req-1.a:b_c", validRequestId("req-1.a:b_c").?);
    try std.testing.expect(validRequestId("bad id") == null);
    try std.testing.expect(validRequestId("bad\nvalue") == null);
    try std.testing.expect(validRequestId("bad/value") == null);
    var long_id: [request_id_max + 1]u8 = undefined;
    @memset(&long_id, 'x');
    try std.testing.expect(validRequestId(&long_id) == null);
    try std.testing.expectEqualStrings("invalid_request_error", safeCode("invalid_request_error").?);
    try std.testing.expect(safeCode("secret-account-detail") == null);
    try std.testing.expect(safeType("service_unavailable") != null);
    try std.testing.expect(safeType("untrusted type") == null);
    try std.testing.expect(structuredRequestRejected("invalid_request_error", ""));
    try std.testing.expect(structuredRequestRejected(null, "invalid_request_error"));
    try std.testing.expect(!structuredRequestRejected("untrusted-code", ""));
}

test "#2032 Responses HTTP attempt metadata is bounded, status-scoped, and resettable" {
    var attempt: Attempt = .{ .ws_error_frame = true };
    attempt.captureHttp("chatgpt-new", 400, "req_fixture_1");
    try std.testing.expectEqual(@as(?u16, 400), attempt.http_status);
    try std.testing.expectEqualStrings("req_fixture_1", attempt.requestId().?);
    attempt.captureHttp("chatgpt-new", 403, "req_fixture_2");
    try std.testing.expect(attempt.http_status == null);
    try std.testing.expect(attempt.requestId() == null);
    try std.testing.expect(!attempt.ws_error_frame);
    attempt.captureHttp("openai", 404, null);
    try std.testing.expect(attempt.http_status == null);
}
