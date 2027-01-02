//! Per-model working guidance, composed at request time (schemaAwarePrompt)
//! so a model switch cannot leave another model's note on the prompt. API
//! features stay in the wire layer; this is only behavior the model must own.
//!
//! GPT-5.6 (sol / terra / luna, the bare `gpt-5.6` alias, gateway `openai/`
//! names): the note follows OpenAI's GPT-5.6 prompting guide. The model is
//! proactive across multi-step work and more concise by default than 5.5, so
//! the note states the autonomy/approval boundary ONCE, names the safe local
//! actions, and adds no brevity rule — repeating "ask first" makes it over-ask,
//! and stacked "be concise" lines cut detail the user wanted. Length control
//! belongs to `text.verbosity`, not to more prose here.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const Provider = @import("provider.zig").Provider;
const ladder = @import("subagent_tier_ladder.zig");
const pin = @import("subagent_pin.zig");
const cost_classification = @import("cost_classification.zig");
const pricing = @import("pricing.zig");
const bench = @import("bench_priors.zig");

const gpt56 =
    \\
    \\# GPT-5.6 working guidance
    \\For requests to answer, explain, review, diagnose, or plan: inspect the
    \\relevant material and report; do not implement changes unless the request
    \\also asks for them. For requests to change, build, or fix: make the in-scope
    \\local changes and run relevant non-destructive validation without asking.
    \\Reading files, inspecting logs, editing in-scope code, and running tests are
    \\safe local actions. Confirm before external writes, destructive actions, or a
    \\material expansion of scope; the harness's tool approval gates are the only
    \\approval flow — do not invent additional ones.
    \\Before the first tool call of a multi-step task, state the first step in one
    \\or two sentences; afterwards update only when a phase begins or a finding
    \\changes the plan. Finish with the most relevant validation available
    \\(targeted tests, lint or type checks, a build); if it cannot run, say why and
    \\name the next best check.
;

/// Bare model name, without a gateway vendor prefix (`openai/gpt-5.6-luna`).
fn bareName(model: []const u8) []const u8 {
    return model[if (std.mem.lastIndexOfScalar(u8, model, '/')) |i| i + 1 else 0..];
}

pub fn isGpt56(model: []const u8) bool {
    const bare = bareName(model);
    return std.mem.eql(u8, bare, "gpt-5.6") or std.mem.startsWith(u8, bare, "gpt-5.6-");
}

/// Explicit tier requests can go to a different logged-in plan (ADR 0345).
/// Don't invite that hop or run subscription ranking / archive IO at request
/// time. Only check in-memory availability, never render account or model data.
fn otherPlan(id: []const u8) bool {
    const keys = bench.g_keys orelse return false;
    for (pin.subscription_providers) |sid| {
        if (std.mem.eql(u8, sid, id)) continue;
        if (keys.get(sid) != null and cost_classification.costFor(sid, keys.source(sid)) == .plan) return true;
    }
    return false;
}

/// Match ordinary tier pins against the live catalog and the *worker* cost
/// ceiling. On a meter, don't recommend a switch on unknown prices either.
fn candidate(base: Provider, l: ladder.TierLadder, tier: ladder.Tier) ?[]const u8 {
    const rung = l.modelFor(tier) orelse return null;
    const model = @import("subagent_selection.zig").liveLadderModel(base.id, rung) orelse return null;
    if (@import("plan_usage_live.zig").isModelBlocked(base.id, model)) return null;
    if (std.mem.eql(u8, base.model, model) or cost_classification.freeAtTheMargin(base)) return model;
    if (!pin.rungAffordableOn(base, model)) return null;
    const current = pricing.priceForProvider(base.id, base.model) orelse return null;
    const next = pricing.priceForProvider(base.id, model) orelse return null;
    return if (next.in + next.out <= current.in + current.out) model else null;
}

/// Advice only, not a routing decision. Never request an exact model or a
/// reasoning effort. The spawn path remains authoritative for all pins.
pub fn workerHint(self: *Agent) ![]const u8 {
    if (self.sub or self.depth != 0 or self.text_only or self.synthesis.enabled or self.call_kind != .root or
        self.compaction_request or self.review_mode or self.subagent_provider_explicit or @import("unharnessed_mode.zig").enabled() or
        !@import("prompts.zig").detectCaps().subagents) return "";
    if (self.hard_policy) |policy| if (!policy.allows("tool.use", "subagent")) return "";
    const worker = self.subagent_provider orelse self.provider;
    if (!std.mem.eql(u8, worker.id, self.provider.id)) return "";
    const l = ladder.forModel(worker.id, worker.model) orelse return "";
    const small = candidate(worker, l, .small);
    const mid = candidate(worker, l, .mid);
    const frontier = candidate(worker, l, .frontier);
    // Single-seat ladders (e.g. Grok) can call the same model two tiers.
    // Asking for a missing small rung could actually change providers.
    if (small == null and mid != null and frontier != null and std.mem.eql(u8, mid.?, frontier.?)) {
        return "Unpinned subagents: omit tier; no distinct local tiers.";
    }
    if (otherPlan(worker.id)) return "";
    // No useful choice: don't spend prompt bytes restating the default.
    for ([_]?[]const u8{ small, mid, frontier }) |maybe| {
        const model = maybe orelse continue;
        if (!std.mem.eql(u8, model, worker.model)) break;
    } else return "";
    return std.mem.concat(self.scratchAlloc(), u8, &.{
        "Respect user/persona pins. Subagent tier:",
        if (small != null) " small for mechanical work;" else "",
        if (mid != null) " mid for routine code;" else "",
        if (frontier != null) " frontier for hard reviews;" else "",
        " else omit.",
    });
}

/// Compose `base` plus the note for the agent's current model, if it has one.
pub fn append(self: *Agent, base: []const u8) ![]const u8 {
    if (isGpt56(self.provider.model)) return std.mem.concat(self.scratchAlloc(), u8, &.{ base, "\n", gpt56 });
    const gemini = @import("gemini_turns.zig"); // ADR 0256
    if (gemini.family(self.provider.model)) return std.mem.concat(self.scratchAlloc(), u8, &.{ base, "\n", gemini.note });
    const nib = @import("prompt_nib.zig"); // ADR 0433
    if (nib.family(self.provider.model)) return nib.append(self, base);
    return @import("prompt_astra.zig").append(self, base);
}

test {
    _ = @import("prompt_astra.zig");
    _ = @import("prompt_nib.zig");
}

test "GPT-5.6 guidance follows the model on every Responses route, and only that family" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var agent: Agent = .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = "openai", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-5.6", .context = 1_050_000 },
        .messages = std.json.Array.init(arena),
        .sub = false,
        .label = "",
        .out = null,
        .sys_normal = "BASE",
    };
    const compose = @import("agent_request_body_responses.zig").schemaAwarePrompt;
    const routes = [_]struct { id: []const u8, model: []const u8 }{
        .{ .id = "openai", .model = "gpt-5.6" },
        .{ .id = "openai", .model = "gpt-5.6-terra" },
        .{ .id = "openai", .model = "gpt-5.6-luna" },
        .{ .id = "codex", .model = "gpt-5.6-sol" },
        .{ .id = "codegraff", .model = "openai/gpt-5.6-sol" },
    };
    for (routes) |r| {
        agent.provider.id = r.id;
        agent.provider.model = r.model;
        const result = try compose(&agent);
        try std.testing.expect(std.mem.startsWith(u8, result, "BASE\n"));
        try std.testing.expect(std.mem.indexOf(u8, result, "# GPT-5.6 working guidance") != null);
        // Stated once: the approval boundary appears a single time, and no
        // brevity instruction rides along (the model is already concise).
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result, "Confirm before"));
        try std.testing.expect(std.mem.indexOf(u8, result, "concise") == null);
        try std.testing.expect(std.mem.indexOf(u8, result, "# Astra working guidance") == null);
    }
    // The schema line still lands after the note.
    agent.output_schema = "{\"type\":\"object\"}";
    const schema = try compose(&agent);
    try std.testing.expect(std.mem.indexOf(u8, schema, "# GPT-5.6 working guidance") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "A JSON output schema is enforced") != null);
    agent.output_schema = null;
    // Not the family: GPT-5.5, GPT-6 Astra (its own note), other vendors.
    for ([_][]const u8{ "gpt-5.5", "gpt-5.4-mini", "grok-4.6", "claude-sonnet-5", "gpt-6-astra" }) |model| {
        agent.provider.id = "openai";
        agent.provider.model = model;
        const result = try compose(&agent);
        try std.testing.expect(std.mem.indexOf(u8, result, "# GPT-5.6 working guidance") == null);
    }
    try std.testing.expect(isGpt56("openai/gpt-5.6-luna"));
    try std.testing.expect(!isGpt56("gpt-5.65"));
}

test "worker tier guidance: only in the verified schema result, never the system prompt or tool catalog" {
    const t = std.testing;
    var state = std.heap.ArenaAllocator.init(t.allocator);
    defer state.deinit();
    const saved_keys = bench.g_keys;
    defer bench.g_keys = saved_keys;
    bench.g_keys = null;
    const fold = @import("native_fold.zig");
    const saved_fold = fold.enabled;
    defer fold.enabled = saved_fold;
    fold.enabled = false;
    const input = try std.json.parseFromSliceLeaky(std.json.Value, state.allocator(), "{\"tools\":[\"subagent\"]}", .{});
    for ([_]struct { id: []const u8, kind: Provider.Kind, model: []const u8 }{
        .{ .id = "chatgpt-new", .kind = .responses, .model = "gpt-6-astra" },
        .{ .id = "openai", .kind = .openai, .model = "gpt-6-astra" },
        .{ .id = "anthropic", .kind = .anthropic, .model = "claude-sonnet-5-5" },
    }) |route| {
        var root = try @import("agent_request_body_responses.zig").testAgentFor(state.allocator(), route.id, route.kind, route.model);
        root.provider.source = if (route.kind == .openai) .environment else .login;
        root.service_tier = .fast;
        root.invalidateRootTools();
        try root.ensureRootTools(route.kind);
        const before = try root.buildBody(root.toolsJson(), false, true, true);
        defer t.allocator.free(before);
        const result = (try fold.handleLoadNative(&root, input)).?;
        try t.expect(!result.is_error);
        const body = try root.buildBody(root.toolsJson(), false, true, true);
        defer t.allocator.free(body);
        try t.expectEqualStrings(before, body);
        for ([_][]const u8{ "small for mechanical work", "mid for routine code", "frontier for hard reviews" }) |hint| {
            try t.expectEqual(@as(usize, 1), std.mem.count(u8, result.text, hint));
            try t.expect(std.mem.indexOf(u8, body, hint) == null);
        }
        const json = try std.json.parseFromSliceLeaky(std.json.Value, state.allocator(), body, .{});
        try t.expectEqualStrings(route.model, json.object.get("model").?.string);
        if (route.kind == .responses) {
            try t.expectEqualStrings("priority", json.object.get("service_tier").?.string);
        } else try t.expect(!json.object.contains("service_tier"));
        try t.expectEqualStrings("system", root.sys_normal);
        try t.expect(root.subagent_provider == null);
    }
}

test "worker tier guidance: live worker catalog and cost ceiling, not root spend or a borrowed plan" {
    const t = std.testing;
    var state = std.heap.ArenaAllocator.init(t.allocator);
    defer state.deinit();
    const saved_keys = bench.g_keys;
    const saved_catalog = pricing.active_model_table;
    defer {
        bench.g_keys = saved_keys;
        pricing.active_model_table = saved_catalog;
    }
    var keys: @import("provider.zig").Keys = .{ .values = @splat(null) };
    bench.g_keys = &keys;
    var root = try @import("agent_request_body_responses.zig").testAgentFor(state.allocator(), "anthropic", .anthropic, "claude-opus-5-5");
    root.provider.source = .environment;
    root.subagent_provider = root.provider;
    root.subagent_provider.?.model = "claude-sonnet-5-5";
    const metered = try workerHint(&root);
    try t.expect(std.mem.indexOf(u8, metered, "small for mechanical work") != null);
    try t.expect(std.mem.indexOf(u8, metered, "frontier") == null);
    try t.expect(keys.set("chatgpt-new", "fixture", .login));
    try t.expectEqualStrings("", try workerHint(&root));
    try t.expect(keys.set("chatgpt-new", "fixture", .environment));
    try t.expectEqualStrings(metered, try workerHint(&root));
    root.subagent_provider.?.model = "unpriced-fixture";
    try t.expectEqualStrings("", try workerHint(&root));
    root.subagent_provider.?.model = "claude-sonnet-5-5";
    root.subagent_provider.?.source = .login;
    pricing.active_model_table = &.{
        .{ .provider = "anthropic", .name = "claude-sonnet-5-5", .context = 128_000 },
        .{ .provider = "anthropic", .name = "claude-opus-5-6", .context = 128_000 },
        .{ .provider = "claude-agent", .name = "claude-haiku-5-5", .context = 128_000 },
    };
    const rotated = try workerHint(&root);
    try t.expect(std.mem.indexOf(u8, rotated, "frontier for hard reviews") != null);
    try t.expect(std.mem.indexOf(u8, rotated, "small") == null);
    try t.expect(std.mem.indexOf(u8, rotated, "claude-") == null);
}

test "worker tier guidance: single-seat Grok, opt-outs, exact pins and non-delegating requests" {
    const t = std.testing;
    var state = std.heap.ArenaAllocator.init(t.allocator);
    defer state.deinit();
    var root = try @import("agent_request_body_responses.zig").testAgentFor(state.allocator(), "xai", .responses, "grok-4.7");
    const single = try workerHint(&root);
    try t.expect(std.mem.indexOf(u8, single, "omit tier") != null);
    try t.expect(std.mem.indexOf(u8, single, "small") == null);
    root.subagent_provider_explicit = true; // --no-subagent-tier, then a session pin
    try t.expectEqualStrings("", try workerHint(&root));
    root.subagent_provider = root.provider;
    try t.expectEqualStrings("", try workerHint(&root));
    root.subagent_provider_explicit = false;
    root.subagent_provider = null;
    root.sub = true;
    try t.expectEqualStrings("", try workerHint(&root));
    root.sub = false;
    root.text_only = true;
    try t.expectEqualStrings("", try workerHint(&root));
    root.text_only = false;
    root.hard_policy = &.{ .statements = &.{.{ .action = "tool.use", .resource = "subagent", .effect = .deny }} };
    try t.expectEqualStrings("", try workerHint(&root));
    root.hard_policy = null;
    root.provider.id = "unknown";
    try t.expectEqualStrings("", try workerHint(&root));
    root.provider.id = "xai";
    const local = @import("no_local_tools.zig");
    const saved = local.lean;
    defer local.lean = saved;
    local.lean = true;
    try t.expectEqualStrings("", try workerHint(&root));
}
