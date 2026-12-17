//! Per-persona and per-spawn worker model pins (#292).
//!
//! #291 (4f9e7a7) made the worker model a SESSION-wide decision: absent an
//! explicit --subagent-model, every child descends one rung of the provider's
//! tier ladder. That is still the default; this module adds the two finer
//! grains the issue asks for, on top of it rather than beside it.
//!
//!   1. A persona in `.harness/agents/<name>.md` or `.toml` may pin itself in
//!      frontmatter — `model: gpt-5.6-terra` (exact) or `tier: mid` (a rung
//!      of whatever ladder the current provider is on). Parsed in fleet.zig
//!      into AgentType.model/.tier; resolved here.
//!   2. One `subagent` call may pin `model` / `tier` for that spawn only.
//!
//! The same two grains can pin reasoning EFFORT — frontmatter `effort: max`
//! or an `effort` param on the call (low|medium|high|xhigh|max|none — the /effort
//! vocabulary minus `ultra`, which is the ultracode prompt switch, not a
//! depth a worker should inherit). Effort is an INDEPENDENT AXIS from
//! model/tier: each falls through spawn → persona → session default on its
//! own, so an effort-only override keeps the persona's model pin (and vice
//! versa). An explicit `none` is only supported by known binary-thinking
//! routes; an unsupported worker pin is refused before inference. Other
//! valid efforts retain the existing per-request rejection fallback.
//!
//! PRECEDENCE (what the tool schema advertises, implemented by `requested`
//! and `resolve` below):
//!
//!     explicit spawn param  >  persona frontmatter  >  session default
//!     (--subagent-model / the #291 ladder)  >  root model
//!
//! Within one level an exact `model` beats a `tier`: it is the more specific
//! statement. Across levels the level wins, so a spawn that says `tier: small`
//! overrides a persona that says `model: gpt-5.6-sol` — otherwise a per-spawn
//! override could not lower a persona's pin, which is its whole point.
//!
//! PROVIDER LOCALITY. A pin resolves FIRST against the catalog rows of the
//! provider the child was ALREADY going to use (root, or --subagent-provider
//! once --allow-cross-provider-subagents consented), and a locally-served
//! name always wins: no boundary crossed, no billing moved. The one
//! exception is FLAT-RATE SUBSCRIPTION ROUTING — a logged-in device-login
//! sub is marginal-cost-zero and the login itself is the user's standing
//! consent for that vendor, so an explicit tier ask (subscriptionRung) or an
//! exact model name the child's provider does not serve (subscriptionModel)
//! may be seated on the sub. Metered cross-provider routing still keeps the
//! startup flag and its consent gate, exactly as #292 requires.
//!
//! GRACEFUL FALLBACK. Every failure to honour a pin resolves to a null
//! provider, which the spawn path reads as "keep the session default".
//! Unknown model name, a name that is real but not served by this provider,
//! an ambiguous abbreviation, an off-vocabulary tier, a provider with no
//! ladder, a rung the family does not have — all of them still produce a
//! working spawn. A fan-out must never die halfway through because one
//! persona file names a model the catalog has since renamed; Outcome.describe
//! supplies the human-readable reason for the trace instead.
//!
//! FLEET SAFETY (#290). Pins are wired into the `subagent` tool only, not
//! workflow phases / pipeline stages. scoreVariants judges the variants of one
//! phase against each other and files the result under the prompt genome, so
//! letting phase tasks vary the model would reintroduce exactly the confound
//! #290 closed. subagent_run.variantProviderClass documents that seam.

const std = @import("std");

const provider_mod = @import("provider.zig");
const Provider = provider_mod.Provider;
const pricing = @import("pricing.zig");
const cost_classification = @import("cost_classification.zig"); // #471: seat billing class (flat-rate login vs metered key)
const bench_priors = @import("bench_priors.zig");
const fleet = @import("fleet.zig");
const selection = @import("subagent_selection.zig");
const catalog_selection = @import("catalog_selection.zig");
const tier_ladder = @import("subagent_tier_ladder.zig");
const route_policy = @import("route_policy.zig"); // #372 learned (shape, role) tier policy

pub const Tier = tier_ladder.Tier;
pub const Cell = route_policy.Cell;
pub const Source = route_policy.Source;

/// Worker reasoning depth (main.zig's ReasoningEffort) — pinnable per persona
/// or per spawn since the #292 follow-up; parsed by `parseEffort` below.
pub const Effort = @import("main.zig").ReasoningEffort;

/// A requested pin, before it has been checked against any catalog. All
/// fields at their defaults means "no opinion" — keep the session default.
pub const Pin = struct {
    model: ?[]const u8 = null,
    /// A parsed ladder rung. Only consulted when `model` is null.
    tier: ?Tier = null,
    /// The request named a `tier` whose value is off-vocabulary. Kept
    /// distinct from "no tier" so a typo is reported rather than silently
    /// falling through to a persona pin the caller was trying to override.
    bad_tier: bool = false,
    /// Reasoning-effort pin — an axis of its own (see module doc), with the
    /// same typo discipline as `bad_tier`.
    effort: ?Effort = null,
    bad_effort: bool = false,
    /// #372 routing trace: the model/tier axis fell through to the persona's
    /// frontmatter rather than being stated on the call, so the trace can say
    /// `source=persona` instead of claiming the user typed it.
    from_persona: bool = false,

    pub fn isNone(self: Pin) bool {
        return self.model == null and self.tier == null and !self.bad_tier and self.effort == null and !self.bad_effort;
    }
};

/// Why a pin did or did not change the child's model. Carried to the trace so
/// an ignored pin is visible rather than silent — the failure a hard error
/// would have made obvious is instead made observable. An ignored pin is also
/// named, with the model that actually ran, at the top of the tool result the
/// parent reads (subagent_pin_note.zig): the trace alone reaches neither the
/// parent model nor the user.
pub const Outcome = enum {
    none, // no pin was requested
    pinned, // honored
    same, // resolved to the model the child already had
    unknown_model, // not an available model on this provider (or ambiguous)
    unknown_tier, // `tier` was not one of frontier/mid/small
    no_ladder, // this provider has no tier ladder
    no_rung, // the ladder has no model at that rung
    rung_pricier, // the rung would cost more than the child's current model
    sub_routed, // the rung went to a logged-in flat-rate subscription instead
    model_sub_routed, // an exact pin the child's provider does not serve went to a logged-in sub that does
    cross_provider_unconsented, // a `<provider>/<model>` pin names another provider and the session has no consent
    no_login, // a `<provider>/<model>` pin names a provider with no key or login

    pub fn describe(self: Outcome) []const u8 {
        return switch (self) {
            .none => "",
            .pinned => "model pin applied",
            .same => "model pin is already the active model",
            .unknown_model => "model pin ignored: not an available model on this provider",
            .unknown_tier => "tier pin ignored: expected frontier, mid or small",
            .no_ladder => "tier pin ignored: this provider has no tier ladder",
            .no_rung => "tier pin ignored: this provider's ladder has no model at that rung",
            .rung_pricier => "tier pin ignored: that rung is pricier than this agent's model — cost never escalates implicitly; pin the model by name to escalate",
            .sub_routed => "tier routed to a logged-in flat-rate subscription — marginal cost zero outranks metered spend; the login is the user's standing consent for that vendor",
            .model_sub_routed => "model pin routed to a logged-in flat-rate subscription that serves it — the child's provider does not; the login is the user's standing consent for that vendor",
            .cross_provider_unconsented => "model pin ignored: it names another provider — start with --allow-cross-provider-subagents to let workers send prompts and code there",
            .no_login => "model pin ignored: no key or login for the provider it names",
        };
    }
};

/// The effort half of Outcome — its own enum because the axes resolve
/// independently and one spawn may need a note about each.
pub const EffortOutcome = enum {
    none,
    pinned,
    unknown_effort,
    unsupported_effort,

    pub fn describe(self: EffortOutcome) []const u8 {
        return switch (self) {
            .none => "",
            .pinned => "effort pin applied",
            .unknown_effort => "effort pin ignored: expected low, medium, high, xhigh, max or supported none — kept the session default",
            .unsupported_effort => "Off is unsupported by this model; choose a supported effort",
        };
    }
};

/// `provider == null` means the spawn keeps whatever it already had; `effort
/// == null` likewise (the worker default, not the root's /effort).
///
/// `source` (#372) names WHICH layer chose the model, for the routing trace:
/// an exact pin reports explicit-pin/persona, a tier reports learned-policy
/// when the (shape, role) cell re-seated the rung and ladder when it did not.
/// A no-opinion Resolved keeps the default, and the caller reports the
/// session-level decision it fell back to.
pub const Resolved = struct { provider: ?Provider = null, outcome: Outcome = .none, effort: ?Effort = null, effort_outcome: EffortOutcome = .none, source: Source = .session_default };

fn trimmed(v: std.json.Value) ?[]const u8 {
    if (v != .string) return null;
    const s = std.mem.trim(u8, v.string, " \t\r\n");
    return if (s.len == 0) null else s;
}

/// The `effort` pin vocabulary: /effort's levels minus `ultra`, which is the
/// ultracode prompt switch rather than a reasoning depth a delegated worker
/// should inherit. Off-vocabulary parses to null — the caller decides whether
/// that is "no opinion" (a frontmatter load) or a reportable typo (a spawn's
/// stated override).
pub fn parseEffort(s: []const u8) ?Effort {
    const e = std.meta.stringToEnum(Effort, s) orelse return null;
    return if (e == .ultra) null else e;
}

/// Top reasoning efforts (`xhigh`, `max`) unlock a dual-frontier provider's
/// `hard_frontier` seat (`claude-fable-5-2`); ordinary `tier: "frontier"` asks
/// stay on the shared-pool `frontier` (`claude-opus-5-5`).
pub fn isHardEffort(e: ?Effort) bool {
    return if (e) |x| (x == .xhigh or x == .max) else false;
}

/// The persona's own pin, if `name` matches a loaded agent type. An unknown
/// name is "no opinion", matching resolveOverride/resolveIsolation's
/// never-fail-a-spawn-on-a-typo contract.
pub fn personaPin(name: []const u8) Pin {
    if (name.len == 0) return .{};
    for (fleet.g_agent_types) |t| {
        if (std.mem.eql(u8, t.name, name)) return .{ .model = t.model, .tier = t.tier, .effort = t.effort };
    }
    return .{};
}

/// The pin for one spawn, applying the cross-level half of the precedence
/// rule PER AXIS: an explicit `model`/`tier` on the call replaces the
/// persona's model pin wholesale (it does not merge with it), an explicit
/// `effort` replaces the persona's effort, and each axis the call leaves
/// unstated falls through to the persona on its own — so an effort-only
/// override keeps the persona's model pin, and vice versa. A stated typo
/// (`bad_tier`/`bad_effort`) blocks that axis's fallthrough: the caller was
/// trying to override, and a silent substitution would hide it.
pub fn requested(obj: std.json.ObjectMap) Pin {
    var call: Pin = .{};
    if (obj.get("model")) |v| call.model = trimmed(v);
    if (obj.get("tier")) |v| if (trimmed(v)) |raw| {
        call.tier = Tier.parse(raw);
        call.bad_tier = call.tier == null;
    };
    if (obj.get("effort")) |v| if (trimmed(v)) |raw| {
        call.effort = parseEffort(raw);
        call.bad_effort = call.effort == null;
    };
    const persona: Pin = blk: {
        const v = obj.get("agent") orelse break :blk .{};
        break :blk if (v == .string) personaPin(v.string) else .{};
    };
    if (call.model == null and call.tier == null and !call.bad_tier) {
        call.model = persona.model;
        call.tier = persona.tier;
        call.from_persona = persona.model != null or persona.tier != null;
    }
    if (call.effort == null and !call.bad_effort) call.effort = persona.effort;
    return call;
}

/// Resolve `pin` against `base` — the provider the child would otherwise use.
/// Provider-local: the answer is always `base` with a different model, or no
/// answer at all. Cell-less: the learned policy has no partition to consult
/// and the ladder answers alone, exactly as before #372.
pub fn resolve(base: Provider, pin: Pin) Resolved {
    return resolveIn(base, pin, .{});
}

/// The same resolution, told WHICH (shape, role) policy cell this spawn
/// belongs to. The cell is consulted at exactly ONE point — choosing which
/// model serves an already-requested tier — and only ever to swap in a
/// candidate that DOMINATES the ladder's own answer on quality-per-dollar.
/// An explicit `model` returns before it, so a user pin still outranks every
/// learned preference; the cost ceiling is re-cleared for the swapped model,
/// so learning can never escalate spend either.
pub fn resolveIn(base: Provider, pin: Pin, cell: Cell) Resolved {
    bench_priors.ensureArchiveLoaded();
    const pin_src: Source = if (pin.from_persona) .persona else .explicit_pin;
    if (pin.model) |query| {
        if (qualified(base, query, pin_src)) |r| return r;
        return finish(base, selection.modelForProvider(base.id, query), pin_src);
    }
    if (pin.tier) |tier| {
        const ladder = tier_ladder.forModel(base.id, base.model) orelse return .{ .outcome = .no_ladder };
        const rung = ladder.modelFor(tier) orelse return .{ .outcome = .no_rung };
        const hard = tier == .frontier and isHardEffort(pin.effort);
        var used_hard = false;
        const resolved = blk: {
            if (hard) if (ladder.hard_frontier) |hf| {
                if (!@import("plan_usage_live.zig").isModelBlocked(base.id, hf)) {
                    if (selection.liveLadderModel(base.id, hf)) |hf_resolved| {
                        if (rungAffordableOn(base, hf_resolved)) {
                            used_hard = true;
                            break :blk hf_resolved;
                        }
                    }
                }
            };
            // A ladder rung is still checked against the LIVE catalog (with
            // dynamic family fallback on rotated catalogs): a missing rung must
            // fail soft rather than sending a request that 404s mid-fleet.
            const std_resolved = selection.liveLadderModel(base.id, rung) orelse return .{ .outcome = .unknown_model };
            // COST CEILING: a tier rung may DESCEND price, never raise it — on a
            // multi-vendor catalog an automatic rung must not spend more than the
            // model the user chose. Escalation stays possible by naming the model.
            if (!rungAffordableOn(base, std_resolved)) return .{ .outcome = .rung_pricier };
            break :blk std_resolved;
        };
        // #372: the learned layer sits HERE, below every explicit pin. Do not
        // override an explicit hard-task frontier selection.
        if (!used_hard) {
            if (route_policy.learnedRung(base.id, cell, resolved)) |learned| {
                if (rungAffordableOn(base, learned)) return finish(base, learned, .learned_policy);
            }
        }
        return finish(base, resolved, .ladder);
    }
    if (pin.bad_tier) return .{ .outcome = .unknown_tier };
    return .{};
}

/// Flat-rate, device-login subscription providers. Derived from the specs'
/// `sub_login` declaration rather than listed here, because #471 found this
/// was the FOURTH hardcoded "which providers are subscriptions" list in the
/// tree and they disagreed: xAI has had a real device-code login since
/// oauth.zig's xaiLogin, and its absence from this array is what kept a paid
/// SuperGrok seat out of sub-first routing entirely. codegraff's license
/// stays out for the same reason as before — `sub_login = false`, because it
/// fronts the metered multi-vendor gateway this policy protects the wallet
/// FROM. Order follows provider_specs; bench scores rank the candidates that
/// are actually logged in, so it only breaks exact ties. `pub` since #380:
/// vision_ask.visionSeat searches the same candidates under the same rule.
pub const subscription_providers = blk: {
    var ids: [provider_mod.provider_specs.len][]const u8 = undefined;
    var n: usize = 0;
    for (provider_mod.provider_specs) |spec| {
        if (!spec.sub_login) continue;
        ids[n] = spec.id;
        n += 1;
    }
    const frozen = ids[0..n].*;
    break :blk frozen;
};

/// Direct DeepSeek, or the same family through the codegraff gateway.
/// Both DeepSeek seats outclass gpt-5.6-luna; hopping a DeepSeek session
/// onto Codex's small rung is a capability drop, not a free upgrade.
fn deepseekFamily(p: Provider) bool {
    return std.mem.eql(u8, p.id, "deepseek") or std.mem.startsWith(u8, p.model, "deepseek");
}

/// Resolve a provider's rung model and benchmark score for `(sid, tier, hard)`.
fn rungScoreFor(sid: []const u8, tier: Tier, hard: bool) ?struct { model: []const u8, score: f64 } {
    const ladder = tier_ladder.forProvider(sid) orelse return null;
    const std_rung = ladder.modelFor(tier) orelse return null;
    var used_hard = false;
    const resolved = blk: {
        if (hard) if (ladder.hard_frontier) |hf| {
            if (!@import("plan_usage_live.zig").isModelBlocked(sid, hf)) {
                if (selection.liveLadderModel(sid, hf)) |hf_live| {
                    used_hard = true;
                    break :blk hf_live;
                }
            }
        };
        break :blk selection.liveLadderModel(sid, std_rung) orelse return null;
    };
    const live_frontier = selection.liveLadderModel(sid, ladder.frontier);
    const is_frontier = ladder.isFrontier(resolved) or (if (live_frontier) |lf| std.mem.eql(u8, resolved, lf) else false);
    // Only frontier asks get the frontier fallback bonus so single-model
    // mid rungs (e.g. xAI grok-4.7) do not outrank real mid tiers, and equal
    // 1.0 scores across unbenched plans keep the active plan's own seat.
    const fallback_score: f64 = if (tier == .frontier and (used_hard or is_frontier)) 1.0 else 0;
    const score = bench_priors.scoreFor(sid, resolved) orelse fallback_score;
    return .{ .model = resolved, .score = score };
}

/// SUB-FIRST TIER ROUTING (explicit `tier` asks only — the silent no-tier
/// default still inherits the user's chosen family): a logged-in flat-rate
/// subscription is marginal-cost-zero, so its rung outranks a metered
/// model — except a DeepSeek session (direct or via codegraff), which
/// already sits on seats better than luna and must not be dumped there.
/// The login is still standing consent for an *exact* model pin. Metered
/// cross-provider routing keeps the explicit --subagent-provider bar.
/// When several subs serve the rung, the bench sheet's score picks.
pub fn subscriptionRung(tier: Tier, effort: ?Effort, base: Provider) ?Resolved {
    if (deepseekFamily(base)) return null;
    // MiMo's explicit budget policy is independent of the older benchmark
    // snapshot. Keep Pro/Flash workers local instead of selecting Luna merely
    // because a subscription is also signed in. Explicit model pins still win.
    if (std.mem.eql(u8, base.id, "xiaomi") or std.mem.startsWith(u8, base.model, "mimo-")) return null;
    // Keep Qwen4 gateway workers on their own qwen4-coding -> qwen4-35b-a3b
    // ladder instead of routing tier asks onto another logged-in subscription.
    if (@import("qwen_wire.zig").codegraffQwen4Route(base.id, base.model)) return null;
    if (tier_ladder.forModel(base.id, base.model)) |local| {
        if (local.modelFor(tier)) |rung| {
            if ((pricing.modelAliasEquals(rung, "mimo-v2.6-flash") or pricing.modelAliasEquals(rung, "mimo-v2.6-pro")) and rungAffordableOn(base, rung)) return null;
        }
    }
    const keys = bench_priors.g_keys orelse return null;
    const hard = tier == .frontier and isHardEffort(effort);
    const base_is_plan = cost_classification.forProvider(base) == .sub or blk: {
        if (base.source != .none) break :blk false;
        const bp = keys.providerById(base.id, base.model) catch break :blk false;
        break :blk cost_classification.costFor(base.id, bp.source) == .plan;
    };
    const local_score: ?f64 = if (base_is_plan)
        if (rungScoreFor(base.id, tier, hard)) |lr| lr.score else null
    else
        null;
    var best: ?Resolved = null;
    var best_score: f64 = local_score orelse -1;
    for (subscription_providers) |sid| {
        if (std.mem.eql(u8, sid, base.id)) continue; // the base's own ladder handles it provider-locally
        const cand = rungScoreFor(sid, tier, hard) orelse continue;
        const prov = keys.providerById(sid, cand.model) catch continue; // not logged in → not a candidate
        // Only logged-in flat-rate subscriptions qualify; metered API keys
        // (XAI_API_KEY / ANTHROPIC_API_KEY) on sub-capable specs must not.
        if (cost_classification.costFor(sid, prov.source) != .plan) continue;
        const beats = (best == null and local_score == null) or cand.score > best_score;
        if (beats) {
            // source=ladder: it IS a ladder rung, just the subscription's own.
            best = .{ .provider = prov, .outcome = .sub_routed, .source = .ladder };
            best_score = cand.score;
        }
    }
    return best;
}

/// EXACT-name sub routing, the model axis's counterpart to subscriptionRung:
/// when a pin names a model the child's own provider does not serve, a
/// logged-in flat-rate subscription that DOES serve that exact name (or one
/// of its aliases) honors it — the same standing-consent rule as the tier
/// path, and metered cross-provider keeps its explicit bar. The match is
/// strictly exact/alias, never modelForProvider's substring fallback: a
/// fuzzy hit crossing a provider boundary could seat a model the pin did not
/// name, which is worse than the silent no-op this rescues. Bench scores
/// break the rare tie of two subs serving one name. `src` rides through so
/// the trace still says explicit-pin/persona, not ladder — no rung was
/// consulted.
fn subscriptionModel(query: []const u8, base: Provider, src: Source) ?Resolved {
    const keys = bench_priors.g_keys orelse return null;
    var best: ?Resolved = null;
    var best_score: f64 = -1;
    for (subscription_providers) |sid| {
        if (std.mem.eql(u8, sid, base.id)) continue; // the base's own catalog already answered provider-locally
        for (pricing.models()) |model| {
            if (!std.mem.eql(u8, model.provider, sid)) continue;
            if (!std.mem.eql(u8, model.name, query) and !pricing.modelAliasEquals(model.name, query)) continue;
            const prov = keys.providerById(sid, model.name) catch continue; // not logged in → not a candidate
            if (cost_classification.costFor(sid, prov.source) != .plan) continue;
            const s = bench_priors.scoreFor(sid, model.name) orelse 0;
            if (best == null or s > best_score) {
                best = .{ .provider = prov, .outcome = .model_sub_routed, .source = src };
                best_score = s;
            }
        }
    }
    return best;
}

/// Summed in+out $/1M. An unpriced BASE has no ceiling to enforce (whole
/// subscription families like codex carry no per-token price — blocking
/// there would kill every intra-family rung); a priced base with an unpriced
/// rung cannot prove the rung is not an escalation, so it blocks.
///
/// #471: a flat-rate BASE seat has no ceiling either, and unlike the unpriced
/// case that is not an accident of the sheet. The ceiling exists to stop an
/// automatic rung from spending more than the model the user chose; on a
/// subscription every rung spends the same nothing, so enforcing models.dev
/// list prices there would gate a seat by money nobody is paying. Note the
/// base's own price row can appear at any time — `price_overlay` is rebuilt
/// from a remote sheet on every `graff models refresh` and matches on bare
/// model name — so this cannot rely on `priceFor` returning null.
pub fn rungAffordableOn(base: Provider, rung_model: []const u8) bool {
    if (cost_classification.freeAtTheMargin(base)) return true;
    return rungAffordable(base.model, rung_model);
}

pub fn rungAffordable(base_model: []const u8, rung_model: []const u8) bool {
    const bp = pricing.priceFor(base_model) orelse return true;
    const rp = pricing.priceFor(rung_model) orelse return false;
    if (bp.in + bp.out == 0) return true;
    return rp.in + rp.out <= bp.in + bp.out;
}

/// A pin written `<provider>/<model>` names its provider, so a role persona can
/// seat itself on another service (`model: codegraff/mercury-3` for a scout
/// under a subscription root). The same provider just drops the prefix.
/// Another provider is a boundary crossing: it needs the session's
/// --allow-cross-provider-subagents consent and a login, and then takes the
/// exact name under the rule `--model <provider>/<model>` uses, since a
/// gateway serves models the baked table does not list.
fn qualified(base: Provider, query: []const u8, src: Source) ?Resolved {
    const slash = std.mem.indexOfScalar(u8, query, '/') orelse return null;
    const spec = provider_mod.specFor(query[0..slash]) orelse return null;
    const name = query[slash + 1 ..];
    if (std.mem.eql(u8, spec.id, base.id)) return finish(base, selection.modelForProvider(base.id, name), src);
    if (!selection.g_cross_provider_consent) return .{ .outcome = .cross_provider_unconsented, .source = src };
    const model = selection.modelForProvider(spec.id, name) orelse
        (if (catalog_selection.acceptsExplicitModel(spec, name)) name else return .{ .outcome = .unknown_model, .source = src });
    const keys = bench_priors.g_keys orelse return .{ .outcome = .no_login, .source = src };
    const prov = keys.providerById(spec.id, model) catch return .{ .outcome = .no_login, .source = src };
    return .{ .provider = prov, .outcome = .pinned, .source = src };
}

fn finish(base: Provider, name: ?[]const u8, source: Source) Resolved {
    const resolved = name orelse return .{ .outcome = .unknown_model };
    if (std.mem.eql(u8, resolved, base.model)) return .{ .outcome = .same, .source = source };
    return .{ .provider = base.withModel(resolved), .outcome = .pinned, .source = source };
}

/// The whole chain for one spawn: read the pin off the call (or its persona),
/// route an explicit tier to a logged-in subscription when one serves it
/// better (subscriptionRung; `sub_ok` false = the session pinned workers
/// with --subagent-provider, an explicit human choice no auto-route may
/// override), else resolve the model axis provider-locally against `base`;
/// the effort axis rides through verbatim (it needs no catalog).
///
/// Exact model pins are provider-local FIRST: the child's own provider
/// serving the name crosses no boundary and moves no billing, so it always
/// wins. Only when local resolution comes back unknown_model — the pin would
/// otherwise silently no-op — does subscriptionModel try a logged-in
/// flat-rate sub that serves the exact name, under the same login-is-consent
/// rule as the tier path.
pub fn forSpawn(base: Provider, obj: std.json.ObjectMap, sub_ok: bool) Resolved {
    return forSpawnIn(base, obj, sub_ok, .{});
}

/// forSpawn with the spawn's #372 policy cell attached — the only difference
/// is which (shape, role) evidence the tier axis may consult.
pub fn forSpawnIn(base: Provider, obj: std.json.ObjectMap, sub_ok: bool, cell: Cell) Resolved {
    const pin = requested(obj);
    if (pin.isNone()) return .{};
    const pin_src: Source = if (pin.from_persona) .persona else .explicit_pin;
    var out: Resolved = blk: {
        if (sub_ok) {
            if (pin.model) |q| {
                const local = resolveIn(base, pin, cell);
                if (local.outcome != .unknown_model) break :blk local;
                if (subscriptionModel(q, base, pin_src)) |r| break :blk r;
                break :blk local; // keep the reported unknown_model + its reason
            }
            if (pin.tier) |t| if (subscriptionRung(t, pin.effort, base)) |r| break :blk r;
        }
        break :blk resolveIn(base, pin, cell);
    };
    if (pin.effort) |e| {
        if (e == .none and !@import("effort_route.zig").supportsOff((out.provider orelse base).id, (out.provider orelse base).model)) {
            out.effort_outcome = .unsupported_effort;
        } else {
            out.effort = e;
            out.effort_outcome = .pinned;
        }
    } else if (pin.bad_effort) out.effort_outcome = .unknown_effort;
    return out;
}

/// The live persona's OPERATIONAL frontmatter lines — isolation plus #292's
/// model/tier/effort — arena-allocated and newline-terminated, or "" when it
/// has none.
///
/// Promotion (fleet.promoteAgents) replaces a niche's genome with a better
/// scoring one, and rewrites `<niche>.md` from scratch to do it. Without this
/// the rewrite would silently drop the persona's execution policy, so
/// `/agents promote` would un-pin every persona that had been given a worktree
/// default or a model rung — a config change nobody asked for, made by a
/// command about prompts. Genome and policy are different things; only the
/// former is what promotion is ranking.
pub fn personaPolicyFrontmatter(arena: std.mem.Allocator, name: []const u8) []const u8 {
    for (fleet.g_agent_types) |t| {
        if (!std.mem.eql(u8, t.name, name)) continue;
        const iso = if (t.isolation) |i| std.fmt.allocPrint(arena, "isolation: {s}\n", .{@tagName(i)}) catch "" else "";
        const mdl = if (t.model) |m| std.fmt.allocPrint(arena, "model: {s}\n", .{m}) catch "" else "";
        const rung = if (t.tier) |x| std.fmt.allocPrint(arena, "tier: {s}\n", .{x.label()}) catch "" else "";
        const eff = if (t.effort) |e| std.fmt.allocPrint(arena, "effort: {s}\n", .{@tagName(e)}) catch "" else "";
        const ro: []const u8 = if (t.read_only) "read_only: true\n" else ""; // ADR 0372: promotion must not lift it
        return std.fmt.allocPrint(arena, "{s}{s}{s}{s}{s}", .{ iso, mdl, rung, eff, ro }) catch "";
    }
    return "";
}
