//! Default worker-model tier ladder (#291): a provider-local sibling to fall
//! back on for subagents/workflow-workers/judges when no explicit
//! --subagent-model is given. Kept as its own module (rather than folded
//! into pricing.zig, which is already at the 600-line split ceiling) — pure
//! data + a model_table membership test, no key/provider wiring.
//!
//! Resolution (subagent_selection.zig) descends one rung from wherever the
//! root model sits: a frontier root steps to mid (or straight to small when
//! the family has no mid rung), a mid root steps to small, and a small root
//! has nowhere cheaper and inherits root unchanged.
//!
//! `frontier`/`mid`/`small` here are the ladder's OWN rung labels; they are
//! NOT guaranteed to equal scoring.providerClass(name) for that literal
//! model string — see the "ladder rungs vs providerClass" pinned test in
//! subagent_selection.zig: the GPT-6 family and DeepSeek flash now agree
//! end-to-end with providerClass.
const std = @import("std");

const pricing = @import("pricing.zig");

/// The ladder's rung vocabulary, shared by #292's persona frontmatter
/// (`tier: mid`) and the `subagent` tool's `tier` parameter. Spelled the same
/// way in both places on purpose: a tier survives a root-model change, an
/// exact `model:` pin does not.
pub const Tier = enum {
    frontier,
    mid,
    small,

    /// Exact, case-sensitive, closed vocabulary — mirroring
    /// fleet.Isolation.parse. Anything else is "no opinion" (null), never a
    /// nearest-rung guess.
    pub fn parse(s: []const u8) ?Tier {
        if (std.mem.eql(u8, s, "frontier")) return .frontier;
        if (std.mem.eql(u8, s, "mid")) return .mid;
        if (std.mem.eql(u8, s, "small")) return .small;
        return null;
    }

    pub fn label(self: Tier) []const u8 {
        return @tagName(self);
    }
};

pub const TierLadder = struct {
    provider: []const u8,
    frontier: []const u8,
    /// Optional dual-frontier sibling reserved for hard tasks (`effort: xhigh`
    /// or `max`), e.g. `claude-fable-5-2` alongside `claude-opus-5-5`.
    hard_frontier: ?[]const u8 = null,
    mid: ?[]const u8 = null,
    small: ?[]const u8 = null,

    /// The model this provider serves at `tier`, or null when the family has
    /// no such rung (deepseek has no `mid`). Never falls through to a
    /// neighbouring rung — an absent rung means "no opinion", which the
    /// caller turns into the session default rather than a guess.
    pub fn modelFor(self: TierLadder, tier: Tier) ?[]const u8 {
        return switch (tier) {
            .frontier => self.frontier,
            .mid => self.mid,
            .small => self.small,
        };
    }

    pub fn modelForEffort(self: TierLadder, tier: Tier, hard_effort: bool) ?[]const u8 {
        if (tier == .frontier and hard_effort) return self.hard_frontier orelse self.frontier;
        return self.modelFor(tier);
    }

    pub fn isFrontier(self: TierLadder, model: []const u8) bool {
        if (std.mem.eql(u8, self.frontier, model)) return true;
        if (self.hard_frontier) |hf| if (std.mem.eql(u8, hf, model)) return true;
        return false;
    }
};

pub const ladders = [_]TierLadder{
    .{ .provider = "chatgpt-new", .frontier = "gpt-6-astra", .mid = "gpt-6.1-sol", .small = "gpt-6-luna" },
    .{ .provider = "openai", .frontier = "gpt-6-astra", .mid = "gpt-6-sol", .small = "gpt-6-luna" },
    // Dual frontier on Claude: opus-5-5 is the everyday frontier (shared plan
    // pool), fable-5-2 is the hard-task frontier (separate plan pool, selected
    // at effort xhigh/max), sonnet-5-5 is mid ($2/$10), haiku-5-5 is small.
    .{ .provider = "anthropic", .frontier = "claude-opus-5-5", .hard_frontier = "claude-fable-5-2", .mid = "claude-sonnet-5-5", .small = "claude-haiku-5-5" },
    .{ .provider = "claude-agent", .frontier = "claude-opus-5-5", .hard_frontier = "claude-fable-5-2", .mid = "claude-sonnet-5-5", .small = "claude-haiku-5-5" },
    // Flash is the cheaper DeepSeek seat ($0.14/$0.28 vs pro $1.1/$2.2) and
    // still outclasses luna. Pro stays the frontier name a codegraff/direct
    // session actually starts on; small descends to flash instead of hopping
    // to Codex luna. Flash-as-root is off-ladder and inherits.
    .{ .provider = "deepseek", .frontier = "deepseek-v4-pro", .small = "deepseek-v4-flash" },
    .{ .provider = "xiaomi", .frontier = "mimo-v2.6-pro", .small = "mimo-v2.6-flash" },
    // Same family through the gateway login: stay on DeepSeek, do not dump
    // mechanical workers onto a logged-in Codex luna.
    .{ .provider = "codegraff", .frontier = "deepseek-v4-pro", .small = "deepseek-v4-flash" },
    // Kimi's plan is one flagship. k3 is the MID-tier subscription seat —
    // sub-first routing sends `tier:"mid"` here (codex has no mid rung) while
    // `tier:"small"` still lands on codex's luna, which is what the cheap
    // mechanical work (code search, greps, extraction) actually wants. Giving
    // k3 a `small` rung too would let it outscore luna and swallow that tier.
    .{ .provider = "kimi", .frontier = "k3", .mid = "k3" },
    // xAI / SuperGrok is single-model: grok-4.7 or nothing (never descend to
    // legacy grok-4.6 / grok-4.3 / grok-build). Leaves `small` null so cheap
    // mechanical asks can still borrow another logged-in plan's small rung.
    .{ .provider = "xai", .frontier = "grok-4.7", .mid = "grok-4.7" },
};

/// Is `rung` a genuinely cheaper SEAT than `frontier` — strictly less $/MTok
/// on the real price sheet? Unknown on either side answers true: an unpriced
/// model cannot be disproved (a model with no price row at all), and
/// #291's descent must keep working there.
///
/// #471: the bench sheet ranks by $/TASK, which folds the seat's rate together
/// with how many tokens a model burns, so a terser model of the same price
/// reads as "cheaper". That is how `claude-opus-4-8` came to sit under
/// `claude-opus-5` as anthropic's cheap rung while billing the identical
/// $5/$25 per MTok — a descent that saves literally nothing.
pub fn cheaperSeat(frontier: []const u8, rung: []const u8) bool {
    // The SAME model at a lower rung is a one-seat plan describing itself, not
    // a fake descent: Kimi's subscription serves only k3, so k3 is both its
    // frontier and its mid. What the check forbids is a DIFFERENT model that
    // costs the same or more — opus-4-8 under opus-5 — because that trades
    // capability away for nothing.
    if (std.mem.eql(u8, frontier, rung)) return true;
    const fp = pricing.priceFor(frontier) orelse return true;
    const rp = pricing.priceFor(rung) orelse return true;
    if (fp.in + fp.out == 0) return true;
    return rp.in + rp.out < fp.in + fp.out;
}

/// Drop any rung that is not a cheaper seat than the ladder's own frontier.
fn seatChecked(l: TierLadder) TierLadder {
    var out = l;
    if (out.mid) |m| if (!cheaperSeat(out.frontier, m)) {
        out.mid = null;
    };
    if (out.small) |s| if (!cheaperSeat(out.frontier, s)) {
        out.small = null;
    };
    return out;
}

/// The ladder row for a provider, if any. A bench-derived ladder (a
/// .harness/bench.json score/cost sheet — see bench_priors.zig) outranks the
/// compiled table: measured capability+cost beats a hand-picked default. A
/// provider absent from both has no default tiering — roots on it inherit.
///
/// #471: a derived ladder is seat-checked first, and one left with NO cheaper
/// rung at all is not a ladder — it offers no descent — so the compiled row
/// takes over rather than the provider losing its tiering entirely. Measured
/// data still outranks the default whenever it names a real cheaper seat.
pub fn forProvider(provider_id: []const u8) ?TierLadder {
    // xAI is always single-model (grok-4.7 or nothing); never let older
    // bench priors demote it onto legacy grok-4.6 / grok-4.3 / grok-build.
    if (!std.mem.eql(u8, provider_id, "xai")) {
        for (@import("bench_priors.zig").g_ladders) |l| if (std.mem.eql(u8, l.provider, provider_id)) {
            var checked = seatChecked(l);
            if (checked.mid != null or checked.small != null) {
                if (checked.hard_frontier == null) {
                    for (ladders) |compiled| if (std.mem.eql(u8, compiled.provider, provider_id)) {
                        if (compiled.hard_frontier) |hf| {
                            const same_lower = (checked.mid != null and std.mem.eql(u8, checked.mid.?, hf)) or
                                (checked.small != null and std.mem.eql(u8, checked.small.?, hf));
                            if (!same_lower) checked.hard_frontier = hf;
                        }
                        break;
                    };
                }
                return checked;
            }
            break;
        };
    }
    for (ladders) |l| if (std.mem.eql(u8, l.provider, provider_id)) return seatChecked(l);
    return null;
}

/// The multi-vendor catalog may serve MiMo without changing the transport.
/// Preserve DeepSeek sessions; otherwise prefer the current MiMo pair only
/// when both names are actually present on this provider's live catalog.
pub fn forModel(provider_id: []const u8, model: []const u8) ?TierLadder {
    if (@import("qwen_wire.zig").isQwen4Family(model)) {
        var coding: ?[]const u8 = null;
        var fast: ?[]const u8 = null;
        for (pricing.models()) |entry| {
            if (!std.mem.eql(u8, entry.provider, provider_id)) continue;
            if (pricing.modelAliasEquals(entry.name, "qwen4-coding")) coding = entry.name;
            if (pricing.modelAliasEquals(entry.name, "qwen4-35b-a3b")) fast = entry.name;
        }
        if (coding != null and fast != null) return .{ .provider = provider_id, .frontier = coding.?, .small = fast.? };
    }
    if (!std.mem.startsWith(u8, model, "deepseek")) {
        var pro: ?[]const u8 = null;
        var flash: ?[]const u8 = null;
        for (pricing.models()) |entry| {
            if (!std.mem.eql(u8, entry.provider, provider_id)) continue;
            if (pricing.modelAliasEquals(entry.name, "mimo-v2.6-pro")) pro = entry.name;
            if (pricing.modelAliasEquals(entry.name, "mimo-v2.6-flash")) flash = entry.name;
        }
        if (pro != null and flash != null) return .{ .provider = provider_id, .frontier = pro.?, .small = flash.? };
    }
    return claudeSeat(forProvider(provider_id) orelse return null, model);
}

/// A Claude root newer than its rung's named model (Opus 5.6 where the ladder
/// says `claude-opus-5-5`) stands ON that rung (ADR 0422). Off the ladder it
/// would have no rung to descend from, and every unpinned worker would inherit
/// the frontier seat. An Opus root also takes the Sonnet of its own generation
/// as `mid` when the provider lists one. Older generations stay off-ladder.
pub fn claudeSeat(l: TierLadder, model: []const u8) TierLadder {
    const wire = @import("claude_wire.zig");
    const bare = if (std.mem.endsWith(u8, model, "[1m]")) model[0 .. model.len - "[1m]".len] else model;
    const have = wire.version(bare) orelse return l;
    var out = l;
    switch (have.family) {
        .opus => if (wire.newerThan(have, l.frontier)) {
            out.frontier = bare;
            if (l.mid != null) for (pricing.models()) |m| {
                if (!std.mem.eql(u8, m.provider, l.provider)) continue;
                const v = wire.version(m.name) orelse continue;
                if (v.family == .sonnet and v.major == have.major and v.minor == have.minor) out.mid = m.name;
            };
        },
        .sonnet => if (l.mid) |mid| if (wire.newerThan(have, mid)) {
            out.mid = bare;
        },
        else => {},
    }
    return out;
}

test "a newer Claude root sits on its family's rung; an older one stays off (ADR 0422)" {
    const t = std.testing;
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    pricing.active_model_table = &pricing.model_table;
    for ([_][]const u8{ "anthropic", "claude-agent" }) |id| {
        const opus = forModel(id, "claude-opus-5-6[1m]").?;
        try t.expectEqualStrings("claude-opus-5-6", opus.frontier);
        try t.expectEqualStrings("claude-sonnet-5-6", opus.mid.?);
        try t.expectEqualStrings("claude-haiku-5-5", opus.small.?);
        try t.expectEqualStrings("claude-fable-5-2", opus.hard_frontier.?);
        // A Sonnet root keeps the default frontier: it did not choose Opus 5.6.
        const sonnet = forModel(id, "claude-sonnet-5-6").?;
        try t.expectEqualStrings("claude-opus-5-5", sonnet.frontier);
        try t.expectEqualStrings("claude-sonnet-5-6", sonnet.mid.?);
        for ([_][]const u8{ "claude-opus-5-5", "claude-opus-5", "claude-sonnet-4-6", "claude-haiku-5-5" }) |m| {
            const l = forModel(id, m).?;
            try t.expectEqualStrings("claude-opus-5-5", l.frontier);
            try t.expectEqualStrings("claude-sonnet-5-5", l.mid.?);
        }
    }
}

test "subagent tier ladder: every rung is a real model on its own provider (#291)" {
    // Every non-null name must be verified against the shipped model_table
    // before it's usable as a default worker pin — a typo/renamed model here
    // would silently fail every ladder resolution for that provider. Checked
    // against the comptime table, not models(): other tests (and their
    // background work) swap the runtime-active table, and this invariant is
    // about what the binary ships, not what a previous test left active.
    for (ladders) |l| {
        try std.testing.expect(inShippedTable(l.provider, l.frontier));
        if (l.hard_frontier) |hf| try std.testing.expect(inShippedTable(l.provider, hf));
        if (l.mid) |m| try std.testing.expect(inShippedTable(l.provider, m));
        if (l.small) |s| try std.testing.expect(inShippedTable(l.provider, s));
    }
}

fn inShippedTable(provider_id: []const u8, model: []const u8) bool {
    for (pricing.model_table) |m| {
        if (std.mem.eql(u8, m.provider, provider_id) and std.mem.eql(u8, m.name, model)) return true;
    }
    return false;
}

test "forProvider: known providers found, others null" {
    try std.testing.expectEqualStrings("gpt-6-astra", forProvider("chatgpt-new").?.frontier);
    try std.testing.expect(forProvider("codex") == null); // callers hold canonical provider ids (ADR 0400)
    try std.testing.expectEqualStrings("gpt-6.1-sol", forProvider("chatgpt-new").?.mid.?);
    try std.testing.expectEqualStrings("claude-fable-5-2", forProvider("claude-agent").?.hard_frontier.?);
    try std.testing.expectEqualStrings("deepseek-v4-flash", forProvider("deepseek").?.small.?);
    try std.testing.expectEqualStrings("deepseek-v4-flash", forProvider("codegraff").?.small.?);
    try std.testing.expectEqualStrings("grok-4.7", forProvider("xai").?.frontier);
    try std.testing.expect(forProvider("groq") == null);
}

test "Tier.parse/modelFor: the rung vocabulary #292 pins against (#291 names)" {
    try std.testing.expectEqual(Tier.frontier, Tier.parse("frontier").?);
    try std.testing.expectEqual(Tier.mid, Tier.parse("mid").?);
    try std.testing.expectEqual(Tier.small, Tier.parse("small").?);
    // Case-sensitive and closed: anything off-vocabulary is "no opinion", not
    // a guess — a persona typo must fall through to the session default.
    try std.testing.expect(Tier.parse("Mid") == null);
    try std.testing.expect(Tier.parse("cheap") == null);
    try std.testing.expect(Tier.parse("") == null);
    try std.testing.expectEqualStrings("small", Tier.small.label());

    const plan = forProvider("chatgpt-new").?;
    try std.testing.expectEqualStrings("gpt-6-astra", plan.modelFor(.frontier).?);
    try std.testing.expectEqualStrings("gpt-6.1-sol", plan.modelFor(.mid).?);
    try std.testing.expectEqualStrings("gpt-6-luna", plan.modelFor(.small).?);
    // A family with no such rung answers null rather than the nearest rung.
    try std.testing.expectEqualStrings("deepseek-v4-flash", forProvider("deepseek").?.modelFor(.small).?);
    try std.testing.expectEqualStrings("deepseek-v4-flash", forProvider("codegraff").?.modelFor(.small).?);
}

test "#471 a rung must be a cheaper SEAT, not merely a terser one" {
    // The bug: `claude-opus-4-8` sat under `claude-opus-5` as anthropic's
    // cheap rung because the bench sheet rates it $2.9/task against opus-5's
    // $12.0 — but both bill the identical $5/$25 per MTok, so descending to it
    // saves nothing whatsoever. It is the same seat, one generation older.
    try std.testing.expect(!cheaperSeat("claude-opus-5", "claude-opus-4-8"));
    // Nor may a "rung" cost MORE than the frontier it hangs under.
    try std.testing.expect(!cheaperSeat("claude-opus-5", "claude-fable-5"));
    // sonnet-5 is the real thing: $2/$10 against $5/$25, cheaper on both halves.
    try std.testing.expect(cheaperSeat("claude-opus-5", "claude-sonnet-5"));
    // The GPT-6 rungs are real descents; unknown on either side cannot be
    // disproved, so #291's descent keeps working on unpriced models.
    try std.testing.expect(cheaperSeat("gpt-6-astra", "gpt-6-sol"));
    try std.testing.expect(cheaperSeat("gpt-6-sol", "gpt-6-luna"));
    try std.testing.expect(cheaperSeat("claude-opus-5", "no-such-model"));
}

test "#471 a derived ladder offering no real descent yields to the compiled row" {
    const bench = @import("bench_priors.zig");
    const saved = bench.g_ladders;
    defer bench.g_ladders = saved;

    // What the builtin sheet actually derives for anthropic today. Both rungs
    // fail the seat check — fable-5 is pricier than the frontier, opus-4-8 is
    // the same price — so this is not a ladder: it offers no descent at all.
    const derived = [_]TierLadder{
        .{ .provider = "anthropic", .frontier = "claude-opus-5", .mid = "claude-fable-5", .small = "claude-opus-4-8" },
    };
    bench.g_ladders = &derived;
    const l = forProvider("anthropic").?;
    try std.testing.expectEqualStrings("claude-opus-5-5", l.frontier); // the compiled row, whole
    try std.testing.expectEqualStrings("claude-fable-5-2", l.hard_frontier.?);
    try std.testing.expectEqualStrings("claude-sonnet-5-5", l.mid.?);
    try std.testing.expectEqualStrings("claude-haiku-5-5", l.small.?); // from the compiled row

    // A derived ladder that DOES name a genuinely cheaper seat still wins:
    // measured data outranks the hand-picked default, which is the whole
    // point of #373. Only the empty-after-checking case yields.
    const real = [_]TierLadder{
        .{ .provider = "anthropic", .frontier = "claude-opus-5", .small = "claude-haiku-5-5" },
    };
    bench.g_ladders = &real;
    try std.testing.expectEqualStrings("claude-haiku-5-5", forProvider("anthropic").?.small.?);
}
