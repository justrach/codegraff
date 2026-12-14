//! Transport progress for request(). The caller owns the ladders and all
//! resend decisions. Only a local error tag crosses the lifecycle boundary;
//! provider bodies, addresses and even the extra H2 diagnostic stay off it.

const Agent = @import("agent.zig").Agent;
const Attempts = @import("agent_request_budget.zig").Attempts;
const http = @import("http.zig");
const lifecycle = @import("turn_lifecycle.zig");

pub const Failure = struct {
    err: anyerror,
    attempt: usize, // failed attempt, 1-based within this ladder
    limit: usize, // total attempts, including the initial send

    pub fn exhausted(f: Failure, agent: *const Agent) void {
        lifecycle.retry(agent, @errorName(f.err), f.attempt, f.limit, 0, http.dnsFailure(f.err), false);
    }

    /// A strict run ceiling can end a ladder early. Don't announce a wait
    /// before this check or reserve a send here: admit still owns that.
    pub fn beforeRetry(f: Failure, agent: *Agent, attempts: *Attempts) !void {
        attempts.beforeRetry(agent) catch |err| {
            f.exhausted(agent);
            return err;
        };
    }

    pub fn wait(f: Failure, agent: *Agent, base_ms: u64) !void {
        // Retry-After is already capped by the transport. Jitter it (or
        // the normal policy delay) just once, for both progress and sleep.
        const delay_ms = @import("retry_jitter.zig").ms(agent.io, base_ms);
        lifecycle.retry(agent, @errorName(f.err), f.attempt, f.limit, delay_ms, http.dnsFailure(f.err), true);
        if (@import("agent_request_scratch.zig").showRecoveredTransportRetry(agent.call_kind)) {
            var h2_buf: [112]u8 = undefined; // leave room for count and delay in the 160-byte pulse
            @import("turn_chrome.zig").emitRetryNotice(agent.io, .{
                .err = f.err,
                .attempt = f.attempt,
                .limit = f.limit,
                .delay_ms = delay_ms,
                .server_hint = (f.err == error.RateLimited or f.err == error.ServerError) and agent.retry_after_ms > 0,
                .h2_label = agent.h2_reset.errorLabel(f.err, &h2_buf),
            });
        }
        try agent.sleepInterruptible(delay_ms);
    }
};
