//! A flat-rate plan outranks a metered key on the same provider — until the
//! plan runs out (#471).
//!
//! kimi and xai (and codex, via ChatGPT) can hold BOTH credentials at once: an
//! API key you are billed for per token, and a subscription you have already
//! paid for. Before this, startup.resolveKeys filled the single `Keys` slot
//! from the environment first and only reached for a login `if (value ==
//! null)`, so the metered key won silently and every call was billed twice
//! over — once to the plan's monthly fee, once to the token meter.
//!
//! The plan wins now. The metered credential is not discarded, though: it is
//! parked here, because "the plan is better" stops being true the moment the
//! plan is exhausted, and a session that dies on a quota wall when a working
//! key is sitting right there would be a worse bug than the one being fixed.
//!
//! HANDOFF IS ONE-WAY AND ANNOUNCED. A quota cap (agent_request's
//! isQuotaExceeded path, not a transient 429) promotes the parked key for the
//! rest of the session and says so. It never silently drifts back: re-testing
//! an exhausted plan mid-run would spend real money discovering that it is
//! still exhausted, and the user needs to know their billing changed anyway.
//!
//! ONE PROMOTION, EVERY AGENT FOLLOWS IT. A parent and its subagents share the
//! plan, so they hit its cap together. The first promotes; every other agent
//! whose plan request then hits the cap moves onto the credential that is now
//! active (handOver) rather than failing. An agent already on that credential
//! is not handed it again, so a spent fallback fails as before (ADR 0384).

const std = @import("std");

const checked = @import("checked.zig");
const provider_mod = @import("provider.zig");
const Keys = provider_mod.Keys;
const n_providers = provider_mod.provider_specs.len;

fn indexOf(provider_id: []const u8) ?usize {
    for (provider_mod.provider_specs, 0..) |spec, i|
        if (std.mem.eql(u8, spec.id, provider_id)) return i;
    return null;
}

/// Parked credentials per provider. Agents on several threads can hit a quota
/// cap at once, so every read and the promote check-and-set happen under the
/// lock (ADR 0383).
const Table = struct {
    value: [n_providers]?[]const u8 = @splat(null),
    source: [n_providers]Keys.CredentialSource = @splat(.none),
    promoted: [n_providers]bool = @splat(false),
    /// Promotions so far, for the life of the process (a re-park after a fresh
    /// sign-in can allow another).
    promotions: [n_providers]u32 = @splat(0),

    fn park(t: *Table, i: usize, value: []const u8, source: Keys.CredentialSource) void {
        t.value[i] = value;
        t.source[i] = source;
        t.promoted[i] = false;
    }

    fn standingBy(t: *const Table, i: usize) bool {
        return t.value[i] != null and !t.promoted[i];
    }
};
var g_table: checked.Mutex(Table) = .init(.{});

/// Park the metered credential a plan is being preferred over.
pub fn park(provider_id: []const u8, value: []const u8, source: Keys.CredentialSource) void {
    const i = indexOf(provider_id) orelse return;
    const t = g_table.lock();
    defer t.release();
    t.get().park(i, value, source);
}

/// A metered credential read only after a plan took the slot (Anthropic's
/// Console profile loads after preferPlan): park it so the plan can still hand
/// over. Never displaces a credential already parked or a non-plan seat.
pub fn parkBehindPlan(provider_id: []const u8, seated: Keys.CredentialSource, value: []const u8, source: Keys.CredentialSource) void {
    if (seated != .login) return;
    const i = indexOf(provider_id) orelse return;
    const t = g_table.lock();
    defer t.release();
    if (t.get().standingBy(i) or t.get().promoted[i]) return;
    t.get().park(i, value, source);
}

/// Is a metered credential standing by for this provider, unused so far?
pub fn standingBy(provider_id: []const u8) bool {
    const i = indexOf(provider_id) orelse return false;
    const t = g_table.lock();
    defer t.release();
    return t.get().standingBy(i);
}

pub fn promoted(provider_id: []const u8) bool {
    const i = indexOf(provider_id) orelse return false;
    const t = g_table.lock();
    defer t.release();
    return t.get().promoted[i];
}

pub fn parkedSource(provider_id: []const u8) Keys.CredentialSource {
    const i = indexOf(provider_id) orelse return .none;
    const t = g_table.lock();
    defer t.release();
    return t.get().source[i];
}

pub const Promotion = struct { key: []const u8, source: Keys.CredentialSource };

/// Hand this provider over to its parked metered credential, once. Returns
/// null when there is nothing parked or the handoff already happened, so the
/// caller falls through to its normal error path rather than looping.
pub fn promote(provider_id: []const u8) ?Promotion {
    const h = handOver(provider_id, null) orelse return null;
    return if (h.first) h.promotion else null;
}

pub fn promotionCount(provider_id: []const u8) u32 {
    const i = indexOf(provider_id) orelse return 0;
    const t = g_table.lock();
    defer t.release();
    return t.get().promotions[i];
}

/// `first` is true for the one caller that made the promotion.
pub const Handover = struct { promotion: Promotion, first: bool };

/// The credential an agent whose plan hit its cap should retry on: the parked
/// one, promoted now if no other agent has promoted it yet, or the one already
/// promoted. Null when nothing is parked, or when `current` (the agent's key)
/// already is that credential, so a spent fallback is never handed out again.
pub fn handOver(provider_id: []const u8, current: ?[]const u8) ?Handover {
    const i = indexOf(provider_id) orelse return null;
    const g = g_table.lock();
    defer g.release();
    const t = g.get();
    const key = t.value[i] orelse return null;
    if (current) |c| if (std.mem.eql(u8, key, c)) return null;
    const first = !t.promoted[i];
    if (first) {
        t.promoted[i] = true;
        t.promotions[i] += 1;
    }
    return .{ .promotion = .{ .key = key, .source = t.source[i] }, .first = first };
}

/// Seat `spec` on its PLAN when one exists, parking whatever metered
/// credential already held the slot. Called per provider from
/// startup.resolveKeys, which owns the "is this provider even in play"
/// gate (#274 — a login refresh is a synchronous network call).
///
/// Only kimi, xai, and zai reach the load here: codegraff's device login is
/// not a flat-rate plan (`sub_login = false`), and codex is resolved earlier
/// because its `env_key` is the CODEX_DISABLED sentinel, so it has no metered
/// key to outrank in the first place.
pub fn preferPlan(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    home: []const u8,
    spec: provider_mod.ProviderSpec,
    value: *?[]const u8,
    source: *Keys.CredentialSource,
) void {
    if (!spec.sub_login) return;
    const oauth = @import("oauth.zig");
    const token = switch (spec.login) {
        .kimi_device => oauth.loadKimiOAuth(io, gpa, arena, home, false, null),
        .xai_device => oauth.loadXaiOAuth(io, gpa, arena, home, false, null),
        .zai_cli => oauth.loadZaiOAuth(io, gpa, arena, home, false, null),
        .chatgpt_browser => @import("oauth_chatgpt.zig").loadChatgptOAuth(io, gpa, arena, home, false, null),
        .anthropic_browser => @import("oauth_anthropic.zig").loadAnthropicOAuth(io, gpa, arena, home, false, null),
        else => null,
    } orelse return;
    if (value.*) |metered| park(spec.id, metered, source.*);
    value.* = token;
    source.* = .login;
}

/// #1556: startup seats plans only for the providers its `--model` selection
/// can observe. A restored session observes its saved provider too, so seat
/// that one plan on demand, as an unscoped startup would have: before the
/// stored-key fill, which only takes empty slots. No-op once it holds a login.
pub fn preferPlanFor(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, home: []const u8, keys: *Keys, provider_id: []const u8) void {
    if (home.len == 0) return;
    const i = indexOf(provider_id) orelse return;
    if (keys.sources[i] == .login) return;
    preferPlan(io, gpa, arena, home, provider_mod.provider_specs[i], &keys.values[i], &keys.sources[i]);
}

/// Seat every subscription plan that a scoped startup skipped, then fill any
/// remaining empty slots from the key store. Called by Agent.ensureStoredKeys
/// when `/model`, `/models`, `/login`, or `graff/models` (ACP) needs all
/// available credentials.
pub fn loadMissingAndPlans(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, home: []const u8, keys: *Keys) void {
    if (home.len == 0) return;
    for (provider_mod.provider_specs, &keys.values, &keys.sources) |spec, *value, *source| {
        if (source.* == .login) continue;
        preferPlan(io, gpa, arena, home, spec, value, source);
    }
    @import("keys_cli.zig").loadMissingStoredKeys(io, gpa, arena, home, keys, .all);
}

test {
    _ = @import("session_load_plan_tests.zig"); // #1556
    _ = @import("credential_failover_siblings_tests.zig");
}

/// Test-only: the table is process-global, like the key store it mirrors.
pub fn resetForTest() void {
    const t = g_table.lock();
    defer t.release();
    t.get().* = .{};
}

test "#471 a parked metered key is handed over once, and only once" {
    resetForTest();
    defer resetForTest();

    try std.testing.expect(!standingBy("kimi"));
    try std.testing.expect(promote("kimi") == null); // nothing parked: no handoff

    park("kimi", "sk-metered", .environment);
    try std.testing.expect(standingBy("kimi"));
    try std.testing.expect(!promoted("kimi"));
    try std.testing.expectEqual(Keys.CredentialSource.environment, parkedSource("kimi"));

    const first = promote("kimi").?;
    try std.testing.expectEqualStrings("sk-metered", first.key);
    try std.testing.expectEqual(Keys.CredentialSource.environment, first.source);
    try std.testing.expect(promoted("kimi"));
    // Standing by is now false: it is in use, not in reserve.
    try std.testing.expect(!standingBy("kimi"));

    // One-way: a second quota wall on the SAME provider must not re-promote
    // and re-announce, it must fall through to the normal error path.
    try std.testing.expect(promote("kimi") == null);

    // Providers are independent, and an unknown id is inert rather than fatal.
    try std.testing.expect(promote("xai") == null);
    try std.testing.expect(promote("no-such-provider") == null);
    try std.testing.expect(!standingBy("no-such-provider"));
}

test "a Console profile read after the Claude plan seated is parked behind it" {
    resetForTest();
    defer resetForTest();

    // Only a plan seat gets a reserve.
    parkBehindPlan("anthropic", .stored, "sk-ant-oat01-console", .profile);
    try std.testing.expect(!standingBy("anthropic"));

    parkBehindPlan("anthropic", .login, "sk-ant-oat01-console", .profile);
    try std.testing.expect(standingBy("anthropic"));
    // An earlier reserve (an env key parked by preferPlan) is kept.
    parkBehindPlan("anthropic", .login, "other", .stored);
    const p = promote("anthropic").?;
    try std.testing.expectEqualStrings("sk-ant-oat01-console", p.key);
    try std.testing.expectEqual(Keys.CredentialSource.profile, p.source);
}

test "quota caps on several threads at once promote exactly once" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();
    park("kimi", "sk-metered", .environment);
    var wins: std.atomic.Value(u32) = .init(0);
    var ts: [8]std.Thread = undefined;
    for (&ts) |*t| t.* = try std.Thread.spawn(.{}, struct {
        fn run(w: *std.atomic.Value(u32)) void {
            for (0..200) |_| {
                if (promote("kimi")) |p| {
                    if (std.mem.eql(u8, p.key, "sk-metered")) _ = w.fetchAdd(1, .monotonic);
                }
                _ = standingBy("kimi");
            }
        }
    }.run, .{&wins});
    for (ts) |t| t.join();
    try std.testing.expectEqual(@as(u32, 1), wins.load(.monotonic));
    try std.testing.expect(promoted("kimi"));
}
