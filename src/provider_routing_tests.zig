const std = @import("std");
const pricing = @import("pricing.zig");
const provider = @import("provider.zig");
const Keys = provider.Keys;
const provider_specs = provider.provider_specs;

test "providerFor (#294): a catalogued model with no keyed provider fails instead of routing to the gateway" {
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    pricing.active_model_table = &.{.{ .provider = "codex", .name = "native-only-fixture", .context = 270_000 }};
    // The reported symptom: an expired ~/.codex/auth.json made a Codex-only
    // model resolve to the CodeGraff gateway, so the user saw a balance/credits
    // error while trying to use Codex. native-only-fixture is catalogued ONLY under
    // provider `codex`, which makes it the exact reproduction.
    try std.testing.expect(pricing.providerModelInTable("codex", "native-only-fixture"));
    try std.testing.expect(!pricing.providerModelInTable("openai", "native-only-fixture"));
    try std.testing.expect(!pricing.providerModelInTable("codegraff", "native-only-fixture"));

    // Everything keyed EXCEPT codex — i.e. the login expired mid-session.
    var values: [provider_specs.len]?[]const u8 = @splat("k");
    for (provider_specs, 0..) |spec, i| {
        if (std.mem.eql(u8, spec.id, "codex")) values[i] = null;
    }
    const no_codex = Keys{ .values = values };
    // Before the fix this returned the codegraff gateway carrying native-only-fixture.
    try std.testing.expectError(error.MissingKey, no_codex.providerFor("native-only-fixture"));

    // With the codex credential present it still routes to codex, unchanged.
    const all = Keys{ .values = @splat("k") };
    try std.testing.expectEqualStrings("codex", (try all.providerFor("native-only-fixture")).id);

    pricing.active_model_table = saved;

    // A model served by several providers still falls through to whichever is
    // keyed — losing one credential must not break a model another can serve.
    try std.testing.expectEqualStrings("openai", (try no_codex.providerFor("gpt-6-luna")).id);

    // The gateway fallback survives for genuinely UNCATALOGUED models, which is
    // all it was ever meant to cover.
    try std.testing.expect(!pricing.modelInTable("totally-made-up-model"));
    try std.testing.expectEqualStrings("codegraff", (try no_codex.providerFor("totally-made-up-model")).id);
    try std.testing.expectEqualStrings("anthropic", (try no_codex.providerFor("claude-does-not-exist")).id);
}

test "providerFor: a ChatGPT sign-in outranks a stored OpenAI key for the same bare id" {
    var both: Keys = .{ .values = @splat(null) };
    try std.testing.expect(both.set("chatgpt-new", "plan-token", .login));
    try std.testing.expect(both.set("openai", "sk-rejected", .stored));
    const signed_in = try both.providerFor("gpt-6.2-sol");
    try std.testing.expectEqualStrings("chatgpt-new", signed_in.id);
    try std.testing.expectEqual(Keys.CredentialSource.login, signed_in.source);

    var api_only: Keys = .{ .values = @splat(null) };
    try std.testing.expect(api_only.set("openai", "sk-rejected", .stored));
    const no_plan = try api_only.providerFor("gpt-6.2-sol");
    try std.testing.expectEqualStrings("openai", no_plan.id);
    try std.testing.expectEqual(Keys.CredentialSource.stored, no_plan.source);

    var keyed_not_signed: Keys = .{ .values = @splat(null) };
    try std.testing.expect(keyed_not_signed.set("chatgpt-new", "leftover", .stored));
    try std.testing.expect(keyed_not_signed.set("openai", "sk", .stored));
    try std.testing.expectEqualStrings("openai", (try keyed_not_signed.providerFor("gpt-6.2-sol")).id);

    var codex_plan: Keys = .{ .values = @splat(null) };
    try std.testing.expect(codex_plan.set("codex", "codex-token", .login));
    try std.testing.expect(codex_plan.set("openai", "sk", .stored));
    try std.testing.expectEqualStrings("codex", (try codex_plan.providerFor("gpt-6.2-sol")).id);

    try std.testing.expectEqualStrings("openai", (try both.providerById("openai", "gpt-6.2-sol")).id);
}
