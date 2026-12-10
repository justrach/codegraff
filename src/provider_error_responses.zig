//! Responses-wire terminal error reporting and typed retry history.
const std = @import("std");
const metadata = @import("responses_error_metadata.zig");
const copy = @import("provider_error_copy.zig");
const ResponsesFailure = @import("agent_responses.zig").ResponsesFailure;
const Agent = @import("agent.zig").Agent;

pub fn report(self: *Agent, failure: ResponsesFailure, diagnostic: []const u8, attempts: usize, stall_retries: usize) !void {
    const policy = @import("agent_request_policy.zig");
    if (@import("compaction_window.zig").rejectedByProvider(failure.message, failure.code) or
        policy.isPlanUsageLimit(failure.code) or
        (std.mem.eql(u8, self.provider.id, "chatgpt-new") and policy.isAuthError(failure.authText())))
        return self.sayApiError("{s}", .{diagnostic});
    if (copy.isCyberPolicy(failure.etype, failure.code, failure.message)) copy.g_session_cyber_policy = true;

    const classification = copy.classify(.{
        .provider = self.provider,
        .etype = failure.etype,
        .code = failure.code,
        .message = failure.message,
        .http_status = failure.http_status,
    });
    const has_rejection_evidence = (if (failure.http_status) |status| metadata.captureHttpStatus(status, self.provider.id) else false) or
        metadata.structuredRequestRejected(failure.code, failure.etype);
    var outcomes: []const metadata.Outcome = &.{};
    if (classification.kind == .invalid_request and has_rejection_evidence) {
        const pending = try self.arena.alloc(metadata.Outcome, stall_retries + 1);
        for (pending[0..stall_retries]) |*outcome| outcome.* = .stream_stalled;
        pending[stall_retries] = .request_rejected;
        outcomes = pending;
    }
    const formatted = try copy.format(self.arena, .{
        .provider = self.provider,
        .etype = failure.etype,
        .code = failure.code,
        .message = failure.message,
        .request_id = failure.request_id,
        .http_status = failure.http_status,
        .attempts = @max(attempts, 1),
        .technical_override = diagnostic,
        .safe_wire_metadata = true,
        .attempt_outcomes = outcomes,
    });
    self.last_api_error_detail = formatted.detail;
    try self.sayApiError("{s}", .{formatted.text});
}
