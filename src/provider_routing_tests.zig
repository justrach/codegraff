const std = @import("std");
const pricing = @import("pricing.zig");
const provider = @import("provider.zig");
const Keys = provider.Keys;
const provider_specs = provider.provider_specs;

test "providerFor (#294): a catalogued model with no keyed provider fails instead of routing to the gateway" {
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    pricing.active_model_table = &.{.{ .provider = "chatgpt-new", .name = "native-only-fixture", .context = 270_000 }};
    // The reported symptom: an expired ChatGPT sign-in made a plan-only model
    // resolve to the CodeGraff gateway, so the user saw a balance/credits
    // error while trying to use their plan. native-only-fixture is catalogued
    // ONLY under provider `chatgpt-new`, which makes it the exact reproduction.
    try std.testing.expect(pricing.providerModelInTable("chatgpt-new", "native-only-fixture"));
    try std.testing.expect(!pricing.providerModelInTable("openai", "native-only-fixture"));
    try std.testing.expect(!pricing.providerModelInTable("codegraff", "native-only-fixture"));

    // Everything keyed EXCEPT the plan — i.e. the login expired mid-session.
    var values: [provider_specs.len]?[]const u8 = @splat("k");
    for (provider_specs, 0..) |spec, i| {
        if (std.mem.eql(u8, spec.id, "chatgpt-new")) values[i] = null;
    }
    const no_plan = Keys{ .values = values };
    // Before the fix this returned the codegraff gateway carrying native-only-fixture.
    try std.testing.expectError(error.MissingKey, no_plan.providerFor("native-only-fixture"));

    // With the plan credential present it still routes to the plan, unchanged.
    const all = Keys{ .values = @splat("k") };
    try std.testing.expectEqualStrings("chatgpt-new", (try all.providerFor("native-only-fixture")).id);

    pricing.active_model_table = saved;

    // A model served by several providers still falls through to whichever is
    // keyed — losing one credential must not break a model another can serve.
    try std.testing.expectEqualStrings("openai", (try no_plan.providerFor("gpt-6-luna")).id);

    // The gateway fallback survives for genuinely UNCATALOGUED models, which is
    // all it was ever meant to cover.
    try std.testing.expect(!pricing.modelInTable("totally-made-up-model"));
    try std.testing.expectEqualStrings("codegraff", (try no_plan.providerFor("totally-made-up-model")).id);
    try std.testing.expectEqualStrings("anthropic", (try no_plan.providerFor("claude-does-not-exist")).id);
}

test "providerFor: a ChatGPT sign-in outranks a stored OpenAI key for the same bare id" {
    var both: Keys = .{ .values = @splat(null) };
    try std.testing.expect(both.set("chatgpt-new", "plan-token", .login));
    try std.testing.expect(both.set("openai", "sk-rejected", .stored));
    const signed_in = try both.providerFor("gpt-6.3-astra");
    try std.testing.expectEqualStrings("chatgpt-new", signed_in.id);
    try std.testing.expectEqual(Keys.CredentialSource.login, signed_in.source);

    var api_only: Keys = .{ .values = @splat(null) };
    try std.testing.expect(api_only.set("openai", "sk-rejected", .stored));
    const no_plan = try api_only.providerFor("gpt-6.3-astra");
    try std.testing.expectEqualStrings("openai", no_plan.id);
    try std.testing.expectEqual(Keys.CredentialSource.stored, no_plan.source);

    var keyed_not_signed: Keys = .{ .values = @splat(null) };
    try std.testing.expect(keyed_not_signed.set("chatgpt-new", "leftover", .stored));
    try std.testing.expect(keyed_not_signed.set("openai", "sk", .stored));
    try std.testing.expectEqualStrings("openai", (try keyed_not_signed.providerFor("gpt-6.3-astra")).id);

    // The old `codex` name writes and reads the same seat (ADR 0400).
    var old_name: Keys = .{ .values = @splat(null) };
    try std.testing.expect(old_name.set("codex", "plan-token", .login));
    try std.testing.expect(old_name.set("openai", "sk", .stored));
    try std.testing.expectEqualStrings("chatgpt-new", (try old_name.providerFor("gpt-6.3-astra")).id);

    try std.testing.expectEqualStrings("openai", (try both.providerById("openai", "gpt-6.3-astra")).id);
}

test "GPT-6.3 Astra becomes the signed-in default without changing saved selections" {
    var keys: Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("chatgpt-new", "plan-token", .login));
    const plan = try keys.defaultProvider();
    try std.testing.expectEqualStrings("gpt-6.3-astra", plan.model);
    try std.testing.expectEqualStrings("chatgpt-new", plan.id);

    const saved = try keys.providerById("codex", "gpt-6.2-sol");
    try std.testing.expectEqualStrings("gpt-6.2-sol", saved.model);
    try std.testing.expectEqualStrings("chatgpt-new", saved.id);
}

test "codex is an alias for the ChatGPT sign-in: prefix, saved id, and credential slot (ADR 0400)" {
    try std.testing.expectEqualStrings("chatgpt-new", provider.canonicalId("codex"));
    try std.testing.expectEqualStrings("chatgpt-new", provider.canonicalId("Codex"));
    try std.testing.expectEqualStrings("chatgpt-new", provider.canonicalId("chatgpt"));
    try std.testing.expectEqualStrings("openai", provider.canonicalId("openai"));
    try std.testing.expectEqualStrings("chatgpt-new", provider.specFor("codex").?.id);
    for (provider_specs) |spec| try std.testing.expect(!std.mem.eql(u8, spec.id, "codex"));

    var keys: Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("chatgpt-new", "plan-token", .login));
    try std.testing.expectEqualStrings("plan-token", keys.get("codex").?);
    try std.testing.expectEqual(Keys.CredentialSource.login, keys.source("codex"));
    // A saved session or default that named the old id reopens on the sign-in.
    const saved = try keys.providerById("codex", "gpt-6-sol");
    try std.testing.expectEqualStrings("chatgpt-new", saved.id);
    try std.testing.expectEqualStrings("gpt-6-sol", saved.model);
    try std.testing.expectEqualStrings(provider.specFor("chatgpt-new").?.url, saved.url);
    try std.testing.expectEqualStrings("plan-token", saved.api_key);
    // Without the sign-in the old id has no credential of its own to fall back on.
    const none: Keys = .{ .values = @splat(null) };
    try std.testing.expectError(error.MissingKey, none.providerById("codex", "gpt-6-sol"));
}

test "defaultProvider: a ChatGPT sign-in is seated before the OpenAI key, a bare key in that slot is not (ADR 0400)" {
    var both: Keys = .{ .values = @splat(null) };
    try std.testing.expect(both.set("openai", "sk", .environment));
    try std.testing.expect(both.set("chatgpt-new", "plan-token", .login));
    const plan = try both.defaultProvider();
    try std.testing.expectEqualStrings("chatgpt-new", plan.id);
    try std.testing.expectEqualStrings("plan-token", plan.api_key);
    try std.testing.expectEqualStrings("gpt-6.3-astra", plan.model);
    try std.testing.expect(plan.kind == .responses);
    try std.testing.expectEqualStrings(provider.specFor("chatgpt-new").?.default_model, plan.model);
    // Naming the key route explicitly still means the key.
    const explicit = try both.providerById("openai", "gpt-6-sol");
    try std.testing.expectEqualStrings("openai", explicit.id);
    try std.testing.expectEqualStrings("sk", explicit.api_key);

    var key_only: Keys = .{ .values = @splat(null) };
    try std.testing.expect(key_only.set("openai", "sk", .environment));
    try std.testing.expectEqualStrings("openai", (try key_only.defaultProvider()).id);
    try std.testing.expect(key_only.planBeforeKey("openai") == null);

    var login_only: Keys = .{ .values = @splat(null) };
    try std.testing.expect(login_only.set("chatgpt-new", "plan-token", .login));
    try std.testing.expectEqualStrings("chatgpt-new", (try login_only.defaultProvider()).id);

    // A value in the plan slot that did not come from a sign-in does not outrank the key.
    var not_signed_in: Keys = .{ .values = @splat(null) };
    try std.testing.expect(not_signed_in.set("openai", "sk", .environment));
    try std.testing.expect(not_signed_in.set("chatgpt-new", "leftover", .stored));
    try std.testing.expectEqualStrings("openai", (try not_signed_in.defaultProvider()).id);
    // Only the OpenAI key's seat is swapped: another provider's is left alone.
    try std.testing.expect(both.planBeforeKey("anthropic") == null);
}

test "fallback allowlist: the old codex name admits the ChatGPT sign-in (ADR 0400)" {
    const fallback_config = @import("fallback_config.zig");
    const old = [_][]const u8{"codex"};
    try std.testing.expect(fallback_config.contains(&old, "chatgpt-new"));
    try std.testing.expect(fallback_config.contains(&old, "codex"));
    try std.testing.expect(!fallback_config.contains(&old, "openai"));
    const new = [_][]const u8{"chatgpt-new"};
    try std.testing.expect(fallback_config.contains(&new, "codex"));

    var keys: Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("chatgpt-new", "plan-token", .login));
    try std.testing.expect(keys.set("anthropic", "sk-ant", .environment));
    const tried = [_][]const u8{"anthropic"};
    const next = @import("providers.zig").nextFallbackProvider(keys, "anthropic", &tried, &old).?;
    try std.testing.expectEqualStrings("chatgpt-new", next.id);
    // An allowlist that names only the key route does not admit the plan.
    const key_route = [_][]const u8{"openai"};
    try std.testing.expect(@import("providers.zig").nextFallbackProvider(keys, "anthropic", &tried, &key_route) == null);
}
