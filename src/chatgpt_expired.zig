//! ADR 0384: a ChatGPT sign-in past its expiry that nothing renewed is a
//! signed-out seat, decided from the saved record (oauth_chatgpt_lapse.zig).
//!
//! The Responses route answers such a token with a bare 400 "Bad Request",
//! which read as an unexpected provider error with no way forward. Instead
//! the request is not sent: it takes the path an HTTP 401 takes (the one
//! refresh, ADR 0253's interactive sign-in, then the "sign in again"
//! recovery and its ACP auth_required metadata), on the line REPL and ACP
//! alike, because both run Agent.request.

const std = @import("std");
const Agent = @import("agent.zig").Agent;
const provider = @import("provider.zig");
const recovery = @import("auth_recovery.zig");
const lapse = @import("oauth_chatgpt.zig").lapse;

/// Only the ChatGPT plan's own sign-in has a saved record to judge.
pub fn applies(p: provider.Provider) bool {
    return std.mem.eql(u8, p.id, "chatgpt-new") and p.source == .login;
}

fn state(self: *Agent) lapse.Lapse {
    if (!applies(self.provider)) return .live;
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    return lapse.now(self.io, scratch.allocator(), self.home);
}

/// Before a request goes out, after refreshLoginKeyBeforeSend had its chance
/// to renew: an expired seat goes where a transport 401 goes (agent_request's
/// status arm, `quota.handle(.., "401", ..)`). That either adopts a new token
/// (a refresh that worked, or a finished interactive sign-in), so the request
/// goes out with it, or fails the turn with ProviderAuthenticationFailed.
pub fn beforeSend(self: *Agent, refreshed: *bool) !void {
    if (state(self) == .live) return;
    if (self.tracer) |tr| tr.note("oauth_refresh", "ChatGPT sign-in expired and not renewed; request not sent");
    _ = try @import("agent_request_quota.zig").handle(self, "", "401", "", refreshed);
}

/// The terminal text for an expired seat, else null (the caller keeps
/// auth_recovery.failureText). Both texts keep "sign in again", the phrase
/// clients read as signed out; only a dead record says renewal is over.
pub fn text(self: *Agent) ?[]const u8 {
    const how = state(self);
    if (how == .live) return null;
    const name = if (provider.specFor(self.provider.id)) |spec| spec.display_name else self.provider.id;
    const login = (recovery.forFailure(self.provider, "401", "") orelse return null).login orelse return null;
    const args = std.mem.join(self.arena, " ", login.args) catch return null;
    return switch (how) {
        .live => unreachable,
        .dead => std.fmt.allocPrint(self.arena, "{s} sign-in has expired: sign in again ({s} {s})", .{ name, login.command, args }) catch null,
        .unrenewed => std.fmt.allocPrint(self.arena, "{s} sign-in has expired and could not be renewed just now: try again shortly, or sign in again ({s} {s})", .{ name, login.command, args }) catch null,
    };
}

/// Belt and braces for the wire answer: on an expired seat, a rejection with
/// no structured code (the route's bare 400 "Bad Request") is the expiry.
/// Narrow on purpose: a structured code always speaks for itself, and on a
/// live record a codeless 400 stays an ordinary request error.
pub fn wireFault(self: *Agent, code: ?[]const u8) bool {
    return code == null and state(self) != .live;
}

test {
    _ = @import("chatgpt_expired_tests.zig");
}
