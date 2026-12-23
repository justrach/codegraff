//! Ends a request on a host that has no usable root certificates, such as a
//! stock `debian:*-slim` or `ubuntu` image. No TLS connection can be verified
//! there, and no retry can install a package, so the turn names the cause and
//! the fix instead of spending the network ladder (ADR 0048). Detection is
//! http_client.recoverConstructionTls (HTTP) and http_warm.ensureProcessCa (WSS).

const std = @import("std");
const builtin = @import("builtin");
const Agent = @import("agent.zig").Agent;
const copy = @import("provider_error_copy.zig");

const kind: copy.Kind = .root_certificates;

/// Report the failure once and return the error that ends the turn.
pub fn endRequest(self: *Agent, body_len: usize) anyerror {
    const err = error.TlsRootCertificatesMissing;
    report(self, err) catch |e| return e;
    // No request can succeed until the host changes, so auto-compaction must
    // not send another one and then trim history because it failed.
    self.last_request_ladder_spent = true;
    if (@import("telemetry.zig").g_telem) |t| t.errorEvent("net", @errorName(err));
    if (self.tracer) |tr| {
        tr.note("root_certificates", "the host certificate store is empty; not retried");
        tr.api(self.label, self.sub, self.provider.model, 0, body_len, 0, 0, 0, true);
    }
    if (!self.compaction_request) @import("agent_request_scratch.zig").preserveTransportFailure(self, err) catch |e| return e;
    return error.ApiError;
}

/// Did this turn end here? It is a permanent failure, unlike the spent
/// ladders that share `last_request_ladder_spent`.
pub fn ended(self: *const Agent) bool {
    const detail = self.last_api_error_detail orelse return false;
    return std.mem.eql(u8, detail.kind, kind.asText());
}

pub fn remedy(os: std.Target.Os.Tag) []const u8 {
    return if (os == .linux)
        "Install the ca-certificates package (on Debian or Ubuntu: apt-get install ca-certificates), then try again."
    else
        "Restore the system's root certificates, then try again.";
}

fn report(self: *Agent, err: anyerror) !void {
    const headline = try std.fmt.allocPrint(self.arena, "No usable root certificates were found on this system, so graff cannot open a secure connection to {s}.", .{copy.providerDisplay(self.provider.id)});
    const fix = remedy(builtin.os.tag);
    const technical = try std.fmt.allocPrint(self.arena, "{s} (not retried)", .{@errorName(err)});
    const text = try std.fmt.allocPrint(self.arena, "{s} {s} Technical details — {s}", .{ headline, fix, technical });
    self.last_api_error_detail = .{
        .kind = kind.asText(),
        .attribution = copy.Attribution.local_system.asText(),
        .provider = self.provider.id,
        .model = self.provider.model,
        .maker = copy.makerDisplay(self.provider.id, self.provider.model),
        .headline = headline,
        .remedy = fix,
        .technical = technical,
    };
    self.last_api_error = text;
    try self.say("{s}\n", .{text});
}
