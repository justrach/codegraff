//! ACP wire contract for typed Responses retry failures (#2032).
const std = @import("std");
const engine = @import("acp_engine.zig");
const v2 = @import("acp_v2.zig");
const Detail = @import("provider_error_copy.zig").Detail;

const outcomes = [_]@import("responses_error_metadata.zig").Outcome{ .stream_stalled, .request_rejected };
const fixture_detail: Detail = .{
    .kind = "invalid_request",
    .attribution = "provider",
    .provider = "fixture",
    .model = "synthetic",
    .headline = "The response stalled. The service rejected the automatic retry.",
    .remedy = "Review the technical details, or try again later.",
    .technical = "api error: bad request (status=400)",
    .http_status = 400,
    .attempts = 2,
    .attempt_outcomes = &outcomes,
};

const Fixture = struct {
    fn turn(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror![]const u8 {
        return error.ApiError;
    }

    fn errorMessage(_: *anyopaque, _: anyerror) []const u8 {
        return fixture_detail.headline;
    }

    fn errorDetail(_: *anyopaque, err: anyerror) ?Detail {
        return if (err == error.ApiError) fixture_detail else null;
    }
};

test "#2032 ACP v1 carries typed retry detail while legacy errors stay unchanged" {
    const a = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(a);
    defer state.deinit();
    const arena = state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var typed: engine.Dispatch = .{
        .turn = Fixture.turn,
        .ctx = undefined,
        .error_message = Fixture.errorMessage,
        .error_detail = Fixture.errorDetail,
    };
    try engine.handleLine(&typed, arena, &out.writer, "{\"id\":1,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"}]}}");
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"code\":-32603") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"attempts\":[{\"outcome\":\"stream_stalled\"},{\"outcome\":\"request_rejected\"}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"detail\":{\"kind\":\"invalid_request\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"attempt_outcomes\":[\"stream_stalled\",\"request_rejected\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "graff/reauth") == null);

    out.clearRetainingCapacity();
    var legacy: engine.Dispatch = .{ .turn = Fixture.turn, .ctx = undefined, .error_message = Fixture.errorMessage };
    try engine.handleLine(&legacy, arena, &out.writer, "{\"id\":2,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"}]}}");
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"error\":{\"code\":-32603,\"message\":\"The response stalled") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"data\"") == null);
}

test "#2032 ACP v2 carries typed retry detail in its negotiated metadata" {
    defer v2.resetForTest();
    v2.gate = true;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var out: std.Io.Writer.Allocating = .init(state.allocator());
    try v2.writeFailedDetail(&out.writer, "s", fixture_detail.headline, null, fixture_detail);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "graff/errorDetail") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "stream_stalled") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "request_rejected") != null);
}
