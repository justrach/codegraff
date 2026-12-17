//! Exact gateway charge ingestion; never derive a settled amount from a list rate.
const std = @import("std");

pub fn add(tally: anytype, io: std.Io, input: i64, output: i64, charge_micro_usd: u64) void {
    addUsage(tally, io, input, 0, 0, output, charge_micro_usd);
}

const Agent = @import("agent.zig").Agent;

pub fn noteTokens(self: *Agent, input: i64, cached: i64, written: i64, output: i64) void {
    @import("usage_trace.zig").note(self, input, cached, written, output);
    if (!self.sub) @import("prompt_cache_hud.zig").noteUsage(@intCast(@max(cached, 0)), @intCast(@max(written, 0)));
}

/// Only a top-level gateway receipt replaces the estimate and cache surcharges.
pub fn record(self: *Agent, root: std.json.ObjectMap, input: i64, cached: i64, written: i64, output: i64) bool {
    if (!@import("credit_usage.zig").active(self.provider.id)) return false;
    const charge = @import("pricing_gateway.zig").settledCharge(.{ .object = root }) orelse return false;
    addUsage(&@import("pricing.zig").g_cost, self.io, input, cached, written, output, charge);
    noteTokens(self, input, cached, written, output);
    return true;
}

fn addUsage(tally: anytype, io: std.Io, input: i64, cached: i64, written: i64, output: i64, charge_micro_usd: u64) void {
    tally.mutex.lockUncancelable(io);
    defer tally.mutex.unlock(io);
    tally.api_calls +|= 1;
    tally.in_tokens +|= @intCast(@max(input, 0) +| @max(written, 0));
    tally.cache_tokens +|= @intCast(@max(cached, 0));
    tally.cache_write_tokens +|= @intCast(@max(written, 0));
    tally.out_tokens +|= @intCast(@max(output, 0));
    tally.credits.settledCalls +|= 1;
    tally.credits.settledMicroUsd +|= charge_micro_usd;
    tally.usd += @as(f64, @floatFromInt(charge_micro_usd)) / 1_000_000;
}
