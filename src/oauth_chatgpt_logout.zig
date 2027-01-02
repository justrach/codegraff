//! Sign-out, active-record presence, and login-attempt selection for ChatGPT
//! OAuth (#2074). Split out of `oauth_chatgpt.zig` for the 600-line ceiling.
//!
//! Distinction:
//! - Same-account reauthentication (expired session without explicit sign-out):
//!   the saved record still carries `access` or `refresh`, so `returning` keeps
//!   the issued `oaiapp_…` registration and `login_hint` for consent-free renewal.
//! - Explicit `logout` (or a pre-fix hollow record with neither token): clears
//!   in-memory pending/dead-refresh state and removes the saved record file while
//!   preserving `chatgpt-new-host-id`, so the next sign-in performs a fresh
//!   `dynamic_agent_client` registration with no previous account hint or subject.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const chatgpt = @import("oauth_chatgpt.zig");
const credential_store = @import("credential_store.zig");
const oauth_lock = @import("oauth_lock.zig");

pub const revoke_url = "https://auth.openai.com/api/accounts/oauth/revoke";
const legacy_dir = ".openai";

/// True when `r` represents a real signed-in (or expired same-account) session,
/// false for a hollow pre-fix logged-out record with neither token.
pub fn hasSession(r: chatgpt.Record) bool {
    return r.access.len > 0 or r.refresh.len > 0;
}

/// Active saved sign-in presence. Hollow logged-out records do not count.
pub fn onDisk(io: Io, arena: Allocator, home: []const u8) bool {
    const r = chatgpt.readRecord(io, arena, home) orelse return false;
    return hasSession(r);
}

pub const LoginPlan = struct {
    returning: bool,
    attempt: chatgpt.Attempt,
};

/// Build the authorization attempt from the saved record. Same-account expired
/// sessions reuse `client_id` and `login_hint`; signed-out or hollow records
/// start a fresh dynamic registration with no prior account hint.
pub fn buildLoginAttempt(
    saved: ?chatgpt.Record,
    redirect: []const u8,
    state: []const u8,
    nonce: []const u8,
    challenge: []const u8,
    host_id: []const u8,
) LoginPlan {
    const returning = if (saved) |s| (s.client_id.len > 0 and hasSession(s)) else false;
    return .{
        .returning = returning,
        .attempt = .{
            .client_id = if (returning) saved.?.client_id else chatgpt.dynamic_client,
            .redirect = redirect,
            .state = state,
            .nonce = nonce,
            .challenge = challenge,
            .host_id = host_id,
            .login_hint = if (returning) saved.?.email else "",
        },
    };
}

/// Delete the active and legacy ChatGPT sign-in record files, leaving
/// `chatgpt-new-host-id` intact for the machine identity (ADR 0221).
fn deleteRecordFiles(io: Io, arena: Allocator, home: []const u8) void {
    const cwd = Io.Dir.cwd();
    cwd.deleteFile(io, chatgpt.recordPath(arena, home)) catch {};
    cwd.deleteFile(io, credential_store.oauthPath(arena, home, legacy_dir)) catch {};
}

/// Sign out without stdout printing (used by CLI `logout`, REPL `/logout`, and
/// ACP `graff/logout`). Returns `true` when an active session was removed.
pub fn logoutSilent(io: Io, gpa: Allocator, arena: Allocator, home: []const u8) !bool {
    chatgpt.clearInMemoryState(io);
    const guard = oauth_lock.acquire(io, arena, chatgpt.refreshMutex(), chatgpt.recordPath(arena, home));
    defer if (guard) |g| g.release();
    const maybe_rec = chatgpt.readDiskRecord(io, arena, home);
    const r = maybe_rec orelse {
        deleteRecordFiles(io, arena, home);
        return false;
    };
    if (!hasSession(r)) {
        deleteRecordFiles(io, arena, home);
        return false;
    }
    if (r.refresh.len > 0 and r.client_id.len > 0) {
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();
        const body = try chatgpt.formEncode(arena, &.{
            .{ "token", r.refresh },
            .{ "token_type_hint", "refresh_token" },
            .{ "client_id", r.client_id },
        });
        _ = client.fetch(.{
            .location = .{ .url = revoke_url },
            .method = .POST,
            .payload = body,
            .headers = .{ .content_type = .{ .override = "application/x-www-form-urlencoded" } },
        }) catch {};
    }
    deleteRecordFiles(io, arena, home);
    return true;
}

/// `graff logout chatgpt`: revoke the refresh token and remove the saved
/// account registration so the next sign-in switches accounts cleanly.
pub fn logout(io: Io, gpa: Allocator, arena: Allocator, home: []const u8) !void {
    var obuf: [1024]u8 = undefined;
    var ow = Io.File.stdout().writer(io, &obuf);
    const out = &ow.interface;
    const removed = try logoutSilent(io, gpa, arena, home);
    try out.writeAll(if (removed) "✓ signed out of ChatGPT on this computer\n" else "not signed in to ChatGPT\n");
    try out.flush();
}
