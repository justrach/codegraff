//! Worker routing stratification for variant scoring.
const Provider = @import("provider.zig").Provider;
const providerClass = @import("scoring.zig").providerClass;
const route_policy = @import("route_policy.zig");

/// Capability tier ("frontier" | "mid" | "small") of the model that ran variant
/// `i` of a workflow phase — the provider-class axis of the MAP-Elites cell.
///
/// `seat` is the PHASE's resolved provider (#376). It used to be derived from
/// `ctx` here, on the standing assumption that a phase always ran the session
/// default; route_phase.forPhase may now re-seat a whole phase, so the model
/// a variant actually ran on has to be passed in or every row this feeds would
/// name a model that never ran.
///
/// It is still the same value for every `i`, and that is the #290 property,
/// not an accident: a phase takes ONE seat for all of its workers, so
/// scoreVariants keeps ranking prompt variants that shared a configuration.
/// #292's per-spawn pins likewise still reach `subagent` only, never a phase
/// task or a pipeline stage. The lookup stays per-variant so that whenever a
/// finer grain does reach a phase, this pair of functions is the seam that has
/// to learn about it instead of a phase-level constant going stale.
pub fn variantProviderClass(seat: Provider, i: usize) []const u8 {
    _ = i; // phase-uniform by construction — route_phase.forPhase
    return providerClass(seat.model);
}

/// #376 — the routing STRATUM variant `i` was observed in: the resolved model
/// itself, not its capability bucket.
///
/// providerClass once bucketed gpt-5.6-sol/-terra/-luna identically as
/// "frontier" (the #291 gap, closed since), and a class stays coarser than a
/// model regardless — "frontier" pools sol with bare gpt-5.6 — so a
/// matched-tournament guard keyed on it was blind to a rung-only difference,
/// which made phase routing unsafe. Keyed on this it is not: a phase whose
/// variants somehow spanned two models is refused as unscoreable, and every
/// fitness row records the same value so a cross-run comparison can stratify
/// by it (fitness_strata.zig) rather than averaging over rungs.
pub fn variantStratum(seat: Provider, i: usize) []const u8 {
    _ = i;
    return route_policy.stratumOf(seat.model);
}
