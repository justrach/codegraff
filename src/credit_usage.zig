//! Spending on the Codegraff route only. Process totals are not a wallet
//! balance. Never fetch credentials, open a browser, or initiate a purchase.
const std = @import("std");
const pricing = @import("pricing.zig");
const dashboard = @import("provider_error_copy.zig").billing_dashboard;
const scale = 1_000_000;

pub fn active(id: []const u8) bool {
    return std.mem.eql(u8, id, "codegraff");
}

/// Set once before any model requests. No implicit spending allowance.
pub var limit_micro_usd: ?u64 = null;

pub fn parseLimit(raw: []const u8) ?u64 {
    var amount: u64 = 0;
    var fractional: usize = 0;
    var dot = false;
    if (raw.len == 0 or raw[0] == '.' or raw[raw.len - 1] == '.') return null;
    for (raw) |c| {
        if (c == '.' and !dot) {
            dot = true;
            continue;
        }
        if (!std.ascii.isDigit(c)) return null;
        if (dot) fractional += 1;
        if (fractional > 6) return null;
        amount = std.math.mul(u64, amount, 10) catch return null;
        amount = std.math.add(u64, amount, c - '0') catch return null;
    }
    for (fractional..6) |_| amount = std.math.mul(u64, amount, 10) catch return null;
    return if (amount <= 9_007_199_254_740_991) amount else null;
}

fn dollars(micro: u64) f64 {
    return @as(f64, @floatFromInt(micro)) / scale;
}

/// Updated under CostTally.mutex, including on worker threads. Only confirmed
/// receipts enter settledMicroUsd. All price-sheet calculations are estimates.
pub const Totals = struct {
    estimatedUsd: f64 = 0,
    estimatedCalls: u64 = 0,
    settledMicroUsd: u64 = 0,
    settledCalls: u64 = 0,
    unpricedCalls: u64 = 0,
    missingUsageCalls: u64 = 0,
    uncertainAttempts: u64 = 0,

    pub fn complete(c: Totals) bool {
        return c.unpricedCalls == 0 and c.missingUsageCalls == 0 and c.uncertainAttempts == 0;
    }

    pub fn known(c: Totals) f64 {
        return dollars(c.settledMicroUsd) + c.estimatedUsd;
    }

    pub fn remaining(c: Totals, limit: u64) ?f64 {
        if (!c.complete()) return null;
        return @max(0, dollars(limit -| c.settledMicroUsd) - c.estimatedUsd);
    }

    pub fn status(c: Totals, limit: ?u64) enum { unset, unknown, reached, available } {
        const max = limit orelse return .unset;
        if (max == 0) return .reached;
        const left = c.remaining(max) orelse return .unknown;
        // Allow for floating point addition at the edge of a micro-dollar.
        return if (left < 0.000000000001) .reached else .available;
    }
};

/// A best-effort, invocation-wide stop before the next send, not an account
/// balance or an invoice cap. An unpriced route cannot be budgeted safely.
pub fn refusal(io: std.Io, id: []const u8, model: []const u8) ?[]const u8 {
    const cap = limit_micro_usd orelse return null;
    if (!active(id)) return null;
    const t = pricing.g_cost.snap(io).credits;
    switch (t.status(cap)) {
        .reached => return "Codegraff credit budget reached (--credit-budget); no new request sent. Check /cost or choose another provider with /model.",
        .unknown => return "Codegraff credit spend is incomplete; --credit-budget stopped the next request. Check /cost or choose another provider with /model.",
        else => {},
    }
    if (pricing.priceForProvider(id, model) == null) return "Codegraff model price unknown; --credit-budget stopped the request. Choose a priced model with /model.";
    return null;
}

pub const Report = struct {
    usage: Totals,
    budgetUsd: ?f64,
    remainingBudgetUsd: ?f64,
    budgetStatus: []const u8,
    billingUrl: []const u8 = dashboard,
};

pub fn report(c: Totals, limit: ?u64) Report {
    return .{
        .usage = c,
        .budgetUsd = if (limit) |cap| dollars(cap) else null,
        .remainingBudgetUsd = if (limit) |cap| c.remaining(cap) else null,
        .budgetStatus = @tagName(c.status(limit)),
    };
}

pub fn render(w: *std.Io.Writer, c: pricing.CostTally, limit: ?u64) !void {
    const t = c.credits;
    const r = report(t, limit);
    const s = @import("ansi.zig").style;
    try w.print("{s}Codegraff credits{s} · this run\n", .{ s.bold, s.reset });
    if (t.settledCalls != 0) try w.print("  Settled           ${d:.6}\n", .{dollars(t.settledMicroUsd)});
    if (t.estimatedCalls != 0) try w.print("  Estimated         ${d:.6}\n", .{t.estimatedUsd});
    if (!t.complete()) try w.print("  Incomplete        {d} unpriced, {d} missing usage, {d} uncertain attempts\n", .{ t.unpricedCalls, t.missingUsageCalls, t.uncertainAttempts });
    if (t.estimatedCalls == 0 and t.settledCalls == 0) {
        try w.writeAll(if (t.complete()) "  No credit usage recorded yet\n" else "  Credit spend unknown\n");
    } else if (t.estimatedCalls != 0 and t.settledCalls != 0) {
        const label: []const u8 = if (t.complete()) "Estimated total" else "Known subtotal";
        try w.print("  {s:<18}${d:.6}\n", .{ label, t.known() });
    }
    if (r.budgetUsd) |budget| {
        try w.print("  Credit budget     ${d:.6} · {s}\n", .{ budget, r.budgetStatus });
        if (r.remainingBudgetUsd) |left| try w.print("  Budget left       ${d:.6} (est.)\n", .{left});
        try w.writeAll("  Checked before sends; in-flight calls can exceed it.\n");
    } else try w.writeAll("  Credit budget     not set · --credit-budget USD\n");
    if (c.external_usd > 0) try w.print("  Other API (est.)  ${d:.6} outside credits\n", .{c.external_usd});
    if (c.sub_calls > 0) try w.print("  Subscription      {d} calls included\n", .{c.sub_calls});
    if (c.local_calls > 0) try w.print("  Local             {d} calls\n", .{c.local_calls});
    try w.print("  All routes        {d} calls · {d} in ({d} cached) + {d} out\n", .{ c.api_calls, c.in_tokens +| c.cache_tokens, c.cache_tokens, c.out_tokens });
    if (c.unpriced_calls > t.unpricedCalls or c.missing_usage_calls > t.missingUsageCalls or c.unreported_failed_attempts > t.uncertainAttempts)
        try w.writeAll("  Some costs on other routes are unknown.\n");
    try w.writeAll("  Balance and billing: " ++ dashboard ++ "\n");
}

test "credit budget: parse only non-negative decimal dollars at micro precision" {
    try std.testing.expectEqual(@as(?u64, 0), parseLimit("0"));
    try std.testing.expectEqual(@as(?u64, 1_250_000), parseLimit("1.25"));
    try std.testing.expectEqual(@as(?u64, 1), parseLimit("0.000001"));
    for ([_][]const u8{ "", "-1", "1.2.3", "1e6", "NaN", "0.0000001", "9999999999999999999999" }) |invalid| try std.testing.expect(parseLimit(invalid) == null);
}

test "credit usage: mixed routes separate receipts from estimates and only extend ACP on credits" {
    const io = std.testing.io;
    var tally: pricing.CostTally = .{};
    tally.addForProvider(io, .priced, "codegraff", "mimo-v2.6-pro", 1_000_000, 0, 0, 0);
    tally.addSettled(io, 100, 20, 125_000);
    tally.addForProvider(io, .sub, "codex", "fixture", 200, 0, 0, 5);
    tally.addForProvider(io, .local, "local", "fixture", 15, 0, 0, 10);
    tally.addForProvider(io, .unpriced, "external", "unknown", 15, 0, 0, 10);
    tally.failedFor(io, "external", 1);
    try std.testing.expectApproxEqAbs(@as(f64, 0.435), tally.credits.estimatedUsd, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.44), tally.credits.remaining(1_000_000).?, 1e-9);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render(&out.writer, tally, 1_000_000);
    for ([_][]const u8{ "Settled", "$0.125000", "Estimated", "$0.435000", "Budget left", "$0.440000", dashboard }) |text| try std.testing.expect(std.mem.indexOf(u8, out.written(), text) != null);
    for ([_][]const u8{ "codegraff", "codex", "local", "external" }) |route| {
        var wire: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer wire.deinit();
        try @import("acp_usage.zig").writeForProvider(&wire.writer, "test", &tally, io, route);
        const msg = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, wire.written(), .{});
        defer msg.deinit();
        const usage = msg.value.object.get("params").?.object.get("usage").?.object;
        try std.testing.expectEqual(active(route), usage.contains("codegraffCredits"));
        try std.testing.expectEqual(active(route), std.mem.indexOf(u8, wire.written(), dashboard) != null);
    }
}

test "credit budget: gate the next send, prefer the receipt, never charge direct calls to credits" {
    const io = std.testing.io;
    const old = pricing.g_cost.snap(io);
    const old_limit = limit_micro_usd;
    defer pricing.g_cost = old;
    defer limit_micro_usd = old_limit;
    pricing.g_cost = .{};
    limit_micro_usd = 125_000;
    var agent: @import("agent.zig").Agent = .{
        .io = io,
        .gpa = std.testing.allocator,
        .arena = std.testing.allocator,
        .client = undefined,
        .provider = .{ .id = "codegraff", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "mimo-v2.6-pro", .context = 10000 },
        .messages = .init(std.testing.allocator),
        .session_name = "",
        .sub = true,
        .label = "test",
        .out = null,
    };
    var attempts: @import("agent_request_budget.zig").Attempts = .{};
    try attempts.admit(&agent);
    const msg = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"usage":{"prompt_tokens":100,"completion_tokens":2,"prompt_tokens_details":{"cached_tokens":10}},"codegraff_billing":{"settled":true,"currency":"USD","charge_micro_usd":125000}}
    , .{});
    defer msg.deinit();
    agent.recordUsage(msg.value.object, 100);
    try std.testing.expectEqual(@as(u64, 1), pricing.g_cost.api_calls);
    try std.testing.expectEqual(@as(u64, 10), pricing.g_cost.cache_tokens);
    try std.testing.expectEqual(@as(u64, 125_000), pricing.g_cost.credits.settledMicroUsd);
    try std.testing.expectEqual(@as(u64, 0), pricing.g_cost.credits.estimatedCalls);
    try std.testing.expectError(error.RunBudgetExhausted, attempts.admit(&agent));
    try std.testing.expectEqual(@as(usize, 1), attempts.sent);
    limit_micro_usd = 0;
    agent.provider.id = "external";
    try attempts.admit(&agent);
    agent.recordUsage(msg.value.object, 100);
    try std.testing.expectEqual(@as(u64, 1), pricing.g_cost.credits.settledCalls);
    agent.provider.id = "codegraff";
    try std.testing.expectError(error.RunBudgetExhausted, attempts.admit(&agent));
    limit_micro_usd = 1_000_000;
    try std.testing.expect(refusal(io, "codegraff", "unknown") != null);
    agent.recordUsage(.empty, 100);
    try std.testing.expectEqual(@as(u64, 1), pricing.g_cost.credits.missingUsageCalls);
    try std.testing.expectError(error.RunBudgetExhausted, attempts.beforeRetry(&agent));
    try std.testing.expect(pricing.g_cost.credits.remaining(1_000_000) == null);
    limit_micro_usd = null;
    try attempts.admit(&agent);
}
