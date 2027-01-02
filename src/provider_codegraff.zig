//! Model-specific wire contract for the Codegraff gateway.

const std = @import("std");

pub const responses_url = "https://gateway.codegraff.com/v1/responses";
pub const messages_url = "https://gateway.codegraff.com/v1/messages";

pub const plan_client_code = "coding_plan_client_required";

/// A client restriction, not an expired token or an exhausted allowance.
pub fn planClientRequired(id: []const u8, etype: []const u8, code: ?[]const u8, msg: []const u8) bool {
    return std.mem.eql(u8, id, "codegraff") and (std.mem.eql(u8, code orelse "", plan_client_code) or
        std.mem.eql(u8, etype, plan_client_code) or (code == null and std.mem.eql(u8, msg, plan_client_code)));
}

const Body = union(enum) { h1: *std.http.Client.Response, h2: *@import("http_zig").LineStream };

/// Streaming transports normally discard 403 bodies. Inspect only a small,
/// request-local envelope under a deadline. Nothing but the known code escapes;
/// a broken or stalled body must not turn a denial into a transport retry.
pub fn forbidden(io: std.Io, gpa: std.mem.Allocator, body: Body) anyerror {
    const http = @import("http.zig");
    const Done = union(enum) { matched: bool, timeout: http.WatchdogFired };
    var buf: [2]Done = undefined;
    var sel: std.Io.Select(Done) = .init(io, &buf);
    defer sel.cancelDiscard();
    sel.concurrent(.timeout, http.deadlineStallTask, .{ io, false, 2000 }) catch return error.ProviderAccessDenied;
    sel.concurrent(.matched, readDenial, .{ gpa, body }) catch return error.ProviderAccessDenied;
    const done = sel.await() catch return error.Canceled;
    return if (done == .matched and done.matched) error.CodingPlanClientRequired else error.ProviderAccessDenied;
}

fn readDenial(gpa: std.mem.Allocator, body: Body) bool {
    var bytes: [4096]u8 = undefined;
    var len: usize = 0;
    switch (body) {
        .h1 => |response| {
            const window: usize = switch (response.head.content_encoding) {
                .identity => 0,
                .zstd => std.compress.zstd.default_window_len,
                .deflate, .gzip => std.compress.flate.max_window_len,
                .compress => return false,
            };
            const dbuf = gpa.alloc(u8, window) catch return false;
            defer gpa.free(dbuf);
            var transfer: [64]u8 = undefined;
            var dec: std.http.Decompress = undefined;
            const reader = response.readerDecompressing(&transfer, &dec, dbuf);
            len = reader.readSliceShort(&bytes) catch return false;
        },
        .h2 => |lines| while (len < bytes.len) {
            const n = lines.readChunk(bytes[len..]) catch return false;
            if (n == 0) break;
            len += n;
        },
    }
    if (len == bytes.len) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, bytes[0..len], .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;
    return planClientRequired(
        "codegraff",
        @import("provider_error_copy.zig").errorType(obj),
        @import("agent_request_policy.zig").errorCode(obj),
        @import("util.zig").strFieldObj(obj, "error") orelse "",
    );
}

/// The gateway exposes every alias on Chat Completions, but only native OpenAI
/// and xAI aliases on Responses — Gemini returns 400 there and stays on Chat
/// Completions, and Claude goes to the native Messages endpoint (usesMessages).
/// OpenAI GPT-5.6+ (including Codex `gpt-5.6-*` and GPT-6 `gpt-6-astra`) and
/// grok-4.6 are the Responses set.
pub fn usesResponses(provider_id: []const u8, model: []const u8) bool {
    if (!std.mem.eql(u8, provider_id, "codegraff")) return false;
    if (openaiGptFamily(model)) return true;
    return std.mem.eql(u8, model, "grok-4.6");
}

/// Claude aliases on the gateway speak the native Anthropic Messages API
/// (POST /v1/messages): thinking blocks and signatures, tool_result images,
/// and the 1h cache TTL all survive where Chat Completions translation lost
/// them. The model id must be a Claude name graff can wire.
pub fn usesMessages(provider_id: []const u8, model: []const u8) bool {
    if (!std.mem.eql(u8, provider_id, "codegraff")) return false;
    return @import("claude_wire.zig").version(model) != null;
}

/// GPT-5.6 and every later GPT generation, including Codex suffixes
/// (`gpt-5.6-sol`) and GPT-6 names (`gpt-6-astra`). Earlier GPT aliases
/// (`gpt-5.5`, `gpt-4o`, `gpt-oss-*`) stay on Chat Completions.
pub fn openaiGptFamily(model: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, model, "gpt-")) model["gpt-".len..] else return false;
    if (rest.len == 0) return false;
    if (std.mem.startsWith(u8, rest, "5.")) {
        const after = rest["5.".len..];
        var i: usize = 0;
        while (i < after.len and after[i] >= '0' and after[i] <= '9') i += 1;
        if (i == 0) return false;
        const minor = std.fmt.parseInt(u32, after[0..i], 10) catch return false;
        return minor >= 6;
    }
    var i: usize = 0;
    while (i < rest.len and rest[i] >= '0' and rest[i] <= '9') i += 1;
    if (i == 0) return false;
    const major = std.fmt.parseInt(u32, rest[0..i], 10) catch return false;
    return major >= 6;
}

test "Coding Plan 403: HTTP/2 recognizes only a structured denial across split DATA frames" {
    const h2 = @import("http_zig");
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        \\{"error":"coding_plan_client_required"}
        ,
        \\{"error":{"code":"coding_plan_client_required"}}
        ,
        \\{"error":{"code":"other","message":"coding_plan_client_required"}}
        ,
        "not JSON",
    }, 0..) |body, i| {
        var srv: std.Io.Writer.Allocating = .init(gpa);
        defer srv.deinit();
        try h2.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
        try h2.frame.write(&srv.writer, .{ .typ = .headers, .flags = 4, .stream_id = 1, .payload = "\x08\x03403" });
        try h2.frame.write(&srv.writer, .{ .typ = .data, .flags = 0, .stream_id = 1, .payload = body[0 .. body.len / 2] });
        try h2.frame.write(&srv.writer, .{ .typ = .data, .flags = 1, .stream_id = 1, .payload = body[body.len / 2 ..] });
        var reader: std.Io.Reader = .fixed(srv.written());
        var client: std.Io.Writer.Allocating = .init(gpa);
        defer client.deinit();
        var conn = h2.Conn.init(gpa, &reader, &client.writer);
        defer conn.deinit();
        var lines = try conn.startLines(.{ .method = "POST", .scheme = "https", .authority = "example.invalid", .path = "/v1/chat/completions", .body = "{}" });
        defer lines.deinit();
        try std.testing.expectEqual(@as(u16, 403), try lines.waitStatus());
        const err = forbidden(std.testing.io, gpa, .{ .h2 = &lines });
        try std.testing.expectEqual(if (i < 2) error.CodingPlanClientRequired else error.ProviderAccessDenied, err);
    }
}

test "Codegraff Responses allowlist matches the public gateway contract" {
    for ([_][]const u8{ "gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-6-astra", "gpt-6-sol", "gpt-6.5", "grok-4.6" }) |model|
        try std.testing.expect(usesResponses("codegraff", model));

    for ([_][]const u8{ "gpt-5.5", "gpt-4o", "gpt-oss-120b", "grok-4.3", "gemini-3.7-flash", "glm-5.3-flash" }) |model|
        try std.testing.expect(!usesResponses("codegraff", model));
    try std.testing.expect(!usesResponses("openai", "gpt-5.6"));
    try std.testing.expect(!usesResponses("openai", "gpt-6-astra"));
}

test "Codegraff Messages allowlist: Claude aliases only, and only on codegraff" {
    for ([_][]const u8{ "claude-opus-5-6", "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5" }) |model|
        try std.testing.expect(usesMessages("codegraff", model));

    for ([_][]const u8{ "gpt-6-sol", "gpt-5.6", "grok-4.6", "glm-5.3-flash", "gemini-3.7-flash" }) |model|
        try std.testing.expect(!usesMessages("codegraff", model));
    // Claude names on a direct provider keep their own route.
    try std.testing.expect(!usesMessages("anthropic", "claude-opus-5-5"));
    try std.testing.expect(!usesMessages("openrouter", "anthropic/claude-sonnet-4.6"));
    // A Claude alias on codegraff is Messages, never Responses.
    try std.testing.expect(!usesResponses("codegraff", "claude-opus-5-5"));
}
