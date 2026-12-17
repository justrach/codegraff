//! `graff route <model>…` — dry-run provider seating (#377 follow-up).
//!
//! Answers "which provider, which native spelling, and which billing class
//! would this model land on?" WITHOUT making an API call: the same key
//! resolution as a real session (startup.resolveKeys), the same seat chooser
//! (Keys.providerFor — including the #377 family-alias phase that seats
//! `kimi-k3` on a logged-in kimi instead of the gateway), and the usage
//! footer's cost classifier (cost_classification.forProvider). Dispatched from the
//! `graff models`/`route` block in startup.runSubcommand, so the live catalog
//! caches are already loaded and gateway spellings resolve exactly as they
//! would in-session.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pricing = @import("pricing.zig");
const cost_classification = @import("cost_classification.zig");
const report = @import("route_report.zig");
const provider_mod = @import("provider.zig");
const startup_keys = @import("startup_keys.zig");

pub const Seat = struct {
    pid: []const u8,
    model: []const u8,
    billing: pricing.Billing,
    source: provider_mod.Keys.CredentialSource,
};

pub const Answer = union(enum) {
    unknown,
    no_credential: []const u8, // the resolved catalog name nobody keyed serves
    seat: Seat,
};

/// Pure resolution shared by the command and its tests: catalog-name
/// resolution, then the real provider seat.
pub fn seatFor(keys: provider_mod.Keys, query: []const u8) Answer {
    // A provider-qualified model is an exact seat in --model and /model.
    // Keep this dry run on the same route instead of resolving its bare name
    // again, which could choose another credential for a shared model.
    const qualified = startup_keys.qualifiedProvider(keys, query) catch |err| return switch (err) {
        error.UnknownModel => .unknown,
        error.MissingKey => .{ .no_credential = query },
    };
    if (qualified) |p| return answerFor(p);
    const resolved = pricing.resolveModelName(keys, query) orelse return .unknown;
    const p = keys.providerFor(resolved) catch return .{ .no_credential = resolved };
    return answerFor(p);
}

fn answerFor(p: provider_mod.Provider) Answer {
    return .{ .seat = .{
        .pid = p.id,
        .model = p.model,
        .billing = cost_classification.forProvider(p),
        .source = p.source,
    } };
}

test "qualified route keeps the selected provider and credential" {
    const original = pricing.active_model_table;
    defer pricing.active_model_table = original;
    pricing.active_model_table = &.{
        .{ .provider = "chatgpt-new", .name = "shared-route-fixture", .context = 270_000 },
        .{ .provider = "openai", .name = "shared-route-fixture", .context = 270_000 },
    };
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("chatgpt-new", "login-token", .login));
    try std.testing.expect(keys.set("openai", "metered-token", .session));

    const plan = seatFor(keys, "chatgpt-new/shared-route-fixture");
    try std.testing.expectEqualStrings("chatgpt-new", plan.seat.pid);
    try std.testing.expectEqual(pricing.Billing.sub, plan.seat.billing);
    // The old prefix is the same seat, never the metered key (ADR 0400).
    const old_prefix = seatFor(keys, "codex/shared-route-fixture");
    try std.testing.expectEqualStrings("chatgpt-new", old_prefix.seat.pid);
    try std.testing.expectEqual(pricing.Billing.sub, old_prefix.seat.billing);
    const openai = seatFor(keys, "openai/shared-route-fixture");
    try std.testing.expectEqualStrings("openai", openai.seat.pid);
    try std.testing.expect(openai.seat.billing != .sub);

    var openai_only: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(openai_only.set("openai", "metered-token", .session));
    try std.testing.expect(seatFor(openai_only, "chatgpt-new/shared-route-fixture") == .no_credential);
    // Account catalogs can omit a newly rolled-out model; explicit routing
    // keeps that seat and lets the backend validate it. Metered catalogs stay strict.
    const omitted = seatFor(keys, "chatgpt-new/not-in-catalog");
    try std.testing.expectEqualStrings("chatgpt-new", omitted.seat.pid);
    try std.testing.expectEqualStrings("not-in-catalog", omitted.seat.model);
    try std.testing.expect(seatFor(keys, "openai/not-in-catalog") == .unknown);
}

test "chatgpt/ seats the ChatGPT plan; a bare id prefers that plan when signed in" {
    const original = pricing.active_model_table;
    defer pricing.active_model_table = original;
    pricing.active_model_table = &.{
        .{ .provider = "chatgpt-new", .name = "gpt-6.2-sol", .context = 500_000 },
        .{ .provider = "openai", .name = "gpt-6.2-sol", .context = 1_050_000 },
    };
    var both: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(both.set("chatgpt-new", "plan-token", .login));
    try std.testing.expect(both.set("openai", "sk-rejected", .stored));

    const alias = seatFor(both, "chatgpt/gpt-6.2-sol");
    try std.testing.expectEqualStrings("chatgpt-new", alias.seat.pid);
    try std.testing.expectEqual(provider_mod.Keys.CredentialSource.login, alias.seat.source);
    try std.testing.expectEqual(pricing.Billing.sub, alias.seat.billing);
    const cased = seatFor(both, "ChatGPT/gpt-6.2-sol");
    try std.testing.expectEqualStrings("chatgpt-new", cased.seat.pid);
    const new_id = seatFor(both, "chatgpt-new/gpt-6.2-sol");
    try std.testing.expectEqualStrings("chatgpt-new", new_id.seat.pid);

    const bare_signed_in = seatFor(both, "gpt-6.2-sol");
    try std.testing.expectEqualStrings("chatgpt-new", bare_signed_in.seat.pid);
    try std.testing.expectEqual(pricing.Billing.sub, bare_signed_in.seat.billing);

    const openai = seatFor(both, "openai/gpt-6.2-sol");
    try std.testing.expectEqualStrings("openai", openai.seat.pid);
    try std.testing.expectEqual(provider_mod.Keys.CredentialSource.stored, openai.seat.source);
    try std.testing.expect(openai.seat.billing != .sub);

    var api_only: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(api_only.set("openai", "sk-rejected", .stored));
    const bare_api = seatFor(api_only, "gpt-6.2-sol");
    try std.testing.expectEqualStrings("openai", bare_api.seat.pid);
    try std.testing.expectEqual(provider_mod.Keys.CredentialSource.stored, bare_api.seat.source);
    try std.testing.expect(seatFor(api_only, "chatgpt/gpt-6.2-sol") == .no_credential);
}

pub fn billingLabel(b: pricing.Billing) []const u8 {
    return switch (b) {
        .sub => "subscription, flat-rate",
        .local => "local, no per-token cost",
        .priced => "metered",
        .unpriced => "unpriced (gateway/license)",
    };
}

pub fn command(io: Io, gpa: Allocator, arena: Allocator, environ_map: anytype, sub_args: []const []const u8) !void {
    var obuf: [8 * 1024]u8 = undefined;
    var ow = Io.File.stdout().writer(io, &obuf);
    const out = &ow.interface;
    var rk = try @import("startup.zig").resolveKeys(io, gpa, arena, environ_map, null, null);
    const home = @import("keys_cli.zig").homeEnv(environ_map) orelse "";
    @import("credential_failover.zig").loadMissingAndPlans(io, gpa, arena, home, &rk.keys);
    if (sub_args.len == 0) {
        const d = rk.default_provider;
        try out.print("session default: {s}/{s} · auth: {s} · billing: {s}\n\n", .{ d.id, d.model, d.source.label(), billingLabel(cost_classification.forProvider(d)) });
        // #471: which providers are actually reachable, what each bills, and
        // the worker tiers it offers — the question that decides where every
        // unpinned subagent lands.
        try report.write(out, report.rows(io, arena, rk.keys, home));
        try out.flush();
        return;
    }
    for (sub_args) |q| {
        switch (seatFor(rk.keys, q)) {
            .unknown => try out.print("{s} → ✗ unknown model — run `graff models refresh` or see `graff models`\n", .{q}),
            .no_credential => |m| try out.print("{s} → ✗ '{s}' is catalogued, but no logged-in/keyed provider serves it — `graff login <provider>` or `graff key set`\n", .{ q, m }),
            .seat => |s| {
                try out.print("{s} → {s}/{s} · auth: {s} · billing: {s}", .{ q, s.pid, s.model, s.source.label(), billingLabel(s.billing) });
                if (s.billing == .priced) {
                    if (pricing.priceFor(s.model)) |pr| try out.print(" (${d}/{d} per 1M)", .{ pr.in, pr.out });
                }
                try out.writeAll("\n");
            },
        }
    }
    try out.flush();
}

test "seatFor: family-alias spelling seats the sub, exact names hold, unknown misses" {
    // Sources matter since #471: the flat-rate plan is the LOGIN, so a seat
    // only bills as .sub when its credential came from one.
    const all = provider_mod.Keys{ .values = @splat("k"), .sources = @splat(.login) };
    const kk = seatFor(all, "kimi-k3");
    try std.testing.expectEqualStrings("kimi", kk.seat.pid);
    try std.testing.expectEqualStrings("k3", kk.seat.model);
    try std.testing.expectEqual(pricing.Billing.sub, kk.seat.billing);
    // ADR 0229: with both ChatGPT routes signed in, the plan's sign-in wins.
    const sol = seatFor(all, "gpt-5.6-sol");
    try std.testing.expectEqualStrings("chatgpt-new", sol.seat.pid);
    try std.testing.expectEqual(pricing.Billing.sub, sol.seat.billing);
    try std.testing.expect(seatFor(all, "totally-unknown-zzz") == .unknown);

    // A metered key is never written off as a subscription: XAI_API_KEY bills.
    // KIMI_API_KEY is a Kimi Code console key on the membership quota (#1297).
    const keyed = provider_mod.Keys{ .values = @splat("k"), .sources = @splat(.environment) };
    try std.testing.expect(seatFor(keyed, "grok-4.3").seat.billing != .sub);
    try std.testing.expectEqual(pricing.Billing.sub, seatFor(keyed, "kimi-k3").seat.billing);
}

test "seatFor: catalogued model with no serving credential reports no_credential, not a gateway seat" {
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    pricing.active_model_table = &.{.{ .provider = "chatgpt-new", .name = "native-only-fixture", .context = 270_000 }};
    var values: [provider_mod.provider_specs.len]?[]const u8 = @splat(null);
    for (provider_mod.provider_specs, 0..) |spec, i| {
        if (std.mem.eql(u8, spec.id, "codegraff")) values[i] = "k";
    }
    const only_gateway = provider_mod.Keys{ .values = values };
    // native-only-fixture is catalogued only under chatgpt-new (#294): with just a gateway
    // key it must surface as a credential problem, not silently seat there.
    const a = seatFor(only_gateway, "native-only-fixture");
    try std.testing.expectEqualStrings("native-only-fixture", a.no_credential);
}
