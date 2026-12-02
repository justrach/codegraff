//! ADR 0384: whether a saved ChatGPT sign-in can still be sent.
//!
//! The plan's Responses route answers an access token past `expires_at` with a
//! bare 400 "Bad Request", not the 401 `invalid_token` the recovery path
//! recognises. So graff decides locally: a record past its expiry that
//! nothing can renew is a signed-out seat, and its requests are never sent.
//! Split out of oauth_chatgpt.zig for the 600-line cap; it re-exports this
//! module as `oauth_chatgpt.lapse`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const chatgpt = @import("oauth_chatgpt.zig");
const helpers = @import("oauth_helpers.zig");
const util = @import("util.zig");

pub const Lapse = enum {
    /// Within its lifetime, or no expiry was recorded.
    live,
    /// Past expiry, but a refresh token remains and no final refusal is
    /// recorded: a renewal could still work. Seen right after a renewal
    /// attempt, that attempt failed for now (network, the record lock, or
    /// `earliest_refresh_at` not yet reached), not for good.
    unrenewed,
    /// Past expiry with nothing that can renew it: no refresh token, a
    /// recorded refusal the sign-in service calls unusable, or a refresh token this
    /// process already saw refused. Only a new sign-in helps.
    dead,
};

/// The pure decision, with the clock and the in-process "known dead"
/// verdict passed in so tests can fix both.
pub fn of(r: chatgpt.Record, now_s: i64, known_dead: bool) Lapse {
    if (r.expires_at == 0 or now_s < r.expires_at) return .live;
    if (r.refresh.len == 0 or known_dead or finalRefusal(r.refresh_error)) return .dead;
    return .unrenewed;
}

/// Past `expires_at` and not renewable: the request would be refused.
pub fn expiredUnrenewable(r: chatgpt.Record, now_s: i64) bool {
    return of(r, now_s, false) == .dead;
}

/// The OAuth code in a recorded refusal, which recordRefreshFailure writes
/// as "<when> <code>: <description>". Empty when there is none.
pub fn refusalCode(refresh_error: []const u8) []const u8 {
    const space = std.mem.indexOfScalar(u8, refresh_error, ' ') orelse return "";
    const rest = refresh_error[space + 1 ..];
    return rest[0 .. std.mem.indexOf(u8, rest, ": ") orelse return ""];
}

/// A refusal that ends the sign-in. A transient answer such as
/// `temporarily_unavailable` keeps the refresh token for a later try, so it
/// does not make the record dead.
fn finalRefusal(refresh_error: []const u8) bool {
    const code = refusalCode(refresh_error);
    return helpers.permanentRefreshFailure(code) or std.mem.eql(u8, code, "account_mismatch");
}

/// How the saved sign-in stands now. `.live` when there is no usable record:
/// a signed-out or plan-less record is not an expiry.
pub fn now(io: Io, arena: Allocator, home: []const u8) Lapse {
    const r = chatgpt.readRecord(io, arena, home) orelse return .live;
    if (r.access.len == 0 or !r.planEnabled()) return .live;
    return of(r, @divTrunc(util.unixMs(io), 1000), chatgpt.knownDeadRefresh(r.refresh));
}

const t0: i64 = 1_800_000_000;

fn record(expires_at: i64, refresh: []const u8, refresh_error: []const u8) chatgpt.Record {
    return .{ .access = "tok", .refresh = refresh, .expires_at = expires_at, .refresh_error = refresh_error, .scopes = &.{chatgpt.plan_scope} };
}

test "lapse: a record within its lifetime, or without an expiry, is live" {
    try std.testing.expectEqual(Lapse.live, of(record(t0 + 60, "ref", ""), t0, false));
    try std.testing.expectEqual(Lapse.live, of(record(0, "", "2026-01-01T00:00:00Z invalid_grant: "), t0, false));
    // Not yet expired even with a dead refresh token: the access token still works.
    try std.testing.expectEqual(Lapse.live, of(record(t0 + 60, "", "2026-01-01T00:00:00Z invalid_grant: "), t0, true));
    try std.testing.expect(!expiredUnrenewable(record(t0 + 60, "ref", ""), t0));
    try std.testing.expect(!expiredUnrenewable(record(0, "", ""), t0));
}

test "lapse: expired with a refresh token and no refusal can still be renewed" {
    try std.testing.expectEqual(Lapse.unrenewed, of(record(t0, "ref", ""), t0, false));
    try std.testing.expect(!expiredUnrenewable(record(t0 - 1, "ref", ""), t0));
    // A transient refusal keeps the refresh token, and the record renewable.
    try std.testing.expectEqual(Lapse.unrenewed, of(record(t0 - 1, "ref", "2026-01-01T00:00:00Z temporarily_unavailable: try later"), t0, false));
}

test "lapse: expired with no refresh token, a final refusal, or a known-dead token is dead" {
    try std.testing.expectEqual(Lapse.dead, of(record(t0 - 1, "", ""), t0, false));
    try std.testing.expect(expiredUnrenewable(record(t0 - 1, "", ""), t0));
    try std.testing.expect(expiredUnrenewable(record(t0 - 1, "ref", "2026-01-01T00:00:00Z invalid_grant: "), t0));
    try std.testing.expect(expiredUnrenewable(record(t0 - 1, "ref", "2026-01-01T00:00:00Z account_mismatch: another account"), t0));
    try std.testing.expectEqual(Lapse.dead, of(record(t0 - 1, "ref", ""), t0, true));
}

test "lapse: the refusal code is read from recordRefreshFailure's format" {
    try std.testing.expectEqualStrings("invalid_grant", refusalCode("2026-01-01T00:00:00Z invalid_grant: "));
    try std.testing.expectEqualStrings("temporarily_unavailable", refusalCode("2026-01-01T00:00:00Z temporarily_unavailable: try later"));
    try std.testing.expectEqualStrings("", refusalCode(""));
    try std.testing.expectEqualStrings("", refusalCode("garbled"));
}

test "lapse: now() reads the saved record, offline" {
    const io = std.testing.io;
    const credential_store = @import("credential_store.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    try std.testing.expectEqual(Lapse.live, now(io, a, home)); // no record: not an expiry
    try tmp.dir.createDir(io, ".graff", credential_store.private_dir);
    try tmp.dir.createDir(io, ".graff/credentials", credential_store.private_dir);
    const save = struct {
        fn f(d: std.Io.Dir, alloc: Allocator, r: chatgpt.Record) !void {
            try credential_store.replaceFile(std.testing.io, d, ".graff/credentials/chatgpt-new.json", try chatgpt.serializeRecord(alloc, r, "now"), credential_store.private_file);
        }
    }.f;
    try save(tmp.dir, a, record(1, "", "2026-01-01T00:00:00Z invalid_grant: "));
    try std.testing.expectEqual(Lapse.dead, now(io, a, home));
    var no_plan = record(1, "", "");
    no_plan.scopes = &.{"openid"};
    try save(tmp.dir, a, no_plan);
    try std.testing.expectEqual(Lapse.live, now(io, a, home));
    try save(tmp.dir, a, record(4102444800, "ref", ""));
    try std.testing.expectEqual(Lapse.live, now(io, a, home));
}
