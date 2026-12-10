//! Tests split off provider.zig so the spec table can grow under 600 LOC.

const std = @import("std");
const provider_mod = @import("provider.zig");
const pricing = @import("pricing.zig");

const Keys = provider_mod.Keys;
const Provider = provider_mod.Provider;
const provider_specs = provider_mod.provider_specs;

test "Keys.providerById: exact id wins, unknown id falls back to model routing" {
    const all = Keys{ .values = @splat("k") };
    const p = try all.providerById("anthropic", "claude-opus-4-8");
    try std.testing.expectEqualStrings("anthropic", p.id);
    try std.testing.expectEqualStrings("claude-opus-4-8", p.model);
    const fb = try all.providerById("no-such-provider", "gpt-5.5");
    try std.testing.expectEqualStrings("gpt-5.5", fb.model);
}

test "Keys.build: Kimi follows the live model protocol and auth style" {
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = [_]pricing.ModelInfo{
        .{ .provider = "kimi", .name = "native", .context = 1, .protocol = .kimi },
        .{ .provider = "kimi", .name = "messages", .context = 1, .protocol = .anthropic },
    };
    try std.testing.expect(pricing.activateKimiModels(arena_state.allocator(), &rows));
    var keys = Keys{ .values = @splat(null) };
    for (provider_specs, 0..) |spec, i| {
        if (std.mem.eql(u8, spec.id, "kimi")) keys.values[i] = "token";
    }
    const native = try keys.providerById("kimi", "native");
    try std.testing.expectEqual(Provider.Kind.openai, native.kind);
    try std.testing.expectEqual(Provider.Auth.bearer, native.auth);
    try std.testing.expectEqualStrings(provider_mod.kimi_native_url, native.url);
    const messages = try keys.providerById("kimi", "messages");
    try std.testing.expectEqual(Provider.Kind.anthropic, messages.kind);
    try std.testing.expectEqual(Provider.Auth.x_api_key, messages.auth);
    try std.testing.expectEqualStrings(provider_mod.kimi_anthropic_url, messages.url);
}

test "perOutputCap (#201): window-proportional with an absolute ceiling, keep_recent-safe" {
    var p: Provider = undefined;
    p.context = 270_000;
    try std.testing.expectEqual(@as(usize, 40 * 1024), p.perOutputCap());
    try std.testing.expect(4 * (p.perOutputCap() / 4) < p.context);
    p.context = 4_000_000;
    try std.testing.expectEqual(@as(usize, 40 * 1024), p.perOutputCap());
    p.context = 0;
    try std.testing.expectEqual(@as(usize, 0), p.perOutputCap());
}

test "compactAt (#204): GRAFF_COMPACT_PCT overrides the 80% default, both directions" {
    var p: Provider = undefined;
    p.context = 100_000;
    p.model = "m";
    try std.testing.expectEqual(@as(u64, 80_000), p.compactAt());
    provider_mod.g_compact_pct_override = 70;
    defer provider_mod.g_compact_pct_override = null;
    try std.testing.expectEqual(@as(u64, 70_000), p.compactAt());
    provider_mod.g_compact_pct_override = 95;
    try std.testing.expectEqual(@as(u64, 95_000), p.compactAt());
}

test "gemini routes to google, not the gateway, and carries the real 1M window" {
    const all = Keys{ .values = @splat("k") };
    // Before the google row existed, gemini-* was uncatalogued: providerFor fell
    // through to the codegraff gateway and contextFor returned default_context,
    // so a 1,048,576-token model auto-compacted at 160k. The window is real;
    // the default compaction point is Gemini's own token cap.
    const gemini = try all.providerFor("gemini-3.8-flash");
    try std.testing.expectEqualStrings("google", gemini.id);
    try std.testing.expectEqual(@as(u64, 1_048_576), gemini.context);
    try std.testing.expectEqual(Provider.gemini_compact_tokens, gemini.compactAt());
    // Gemini talks Google's first-party Interactions wire, not the OpenAI
    // compatibility shim, and authenticates with x-goog-api-key.
    try std.testing.expectEqual(Provider.Kind.interactions, gemini.kind);
    try std.testing.expectEqual(Provider.Auth.goog_api_key, gemini.auth);

    // With no GEMINI_API_KEY the model is catalogued but unkeyed, which #294
    // says must fail loudly rather than silently bill the gateway.
    var keyless = Keys{ .values = @splat(null) };
    for (provider_specs, 0..) |spec, i| {
        if (!std.mem.eql(u8, spec.id, "google")) keyless.values[i] = "k";
    }
    try std.testing.expectError(error.MissingKey, keyless.providerFor("gemini-3.8-flash"));
}

test "Keys.build: GRAFF_VERCEL_URL rewires only the Vercel endpoint" {
    const all = Keys{ .values = @splat("k") };
    provider_mod.g_vercel_url_override = provider_mod.vercel_v1_url;
    defer provider_mod.g_vercel_url_override = null;
    const vercel = try all.providerById("vercel", "alibaba/qwen3.8-27b");
    try std.testing.expectEqualStrings(provider_mod.vercel_v1_url, vercel.url);
    const zai = try all.providerById("zai", "glm-5.3");
    try std.testing.expectEqualStrings("https://api.z.ai/api/paas/v4/chat/completions", zai.url);
}

test "Provider.compactAt: auto-compacts at 80% of the context window (long-horizon trigger)" {
    const big = Provider{ .id = "x", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "m", .context = 1_000_000 };
    try std.testing.expectEqual(@as(u64, 800_000), big.compactAt());
    const small = Provider{ .id = "x", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "m", .context = 200_000 };
    try std.testing.expectEqual(@as(u64, 160_000), small.compactAt());
    const zero = Provider{ .id = "x", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "m", .context = 0 };
    try std.testing.expectEqual(@as(u64, 0), zero.compactAt());
}

test "Provider.nearContextLimit: destructive recovery starts at 95% without overflow math" {
    const p: Provider = .{ .id = "x", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "x", .context = 100_000 };
    try std.testing.expect(!p.nearContextLimit(94_999));
    try std.testing.expect(p.nearContextLimit(95_000));
    try std.testing.expect(p.nearContextLimit(std.math.maxInt(u64)));
    var unknown = p;
    unknown.context = 0;
    try std.testing.expect(!unknown.nearContextLimit(std.math.maxInt(u64)));
}

test "Keys.providerFor: known model, claude/gateway fallbacks, missing key" {
    const all = Keys{ .values = @splat("k") };
    const none = Keys{ .values = @splat(null) };
    try std.testing.expectEqualStrings("anthropic", (try all.providerFor("claude-does-not-exist")).id);
    try std.testing.expectEqualStrings("codegraff", (try all.providerFor("totally-made-up-model")).id);
    try std.testing.expectEqualStrings("gpt-5.5", (try all.providerFor("gpt-5.5")).model);
    try std.testing.expectError(error.MissingKey, none.providerFor("claude-opus-4-8"));
}

test "Keys.defaultProvider: first keyed provider on its default model" {
    const all = Keys{ .values = @splat("k") };
    const p = try all.defaultProvider();
    try std.testing.expectEqualStrings("anthropic", p.id); // anthropic leads provider_specs
    try std.testing.expectEqualStrings("claude-opus-5-5", p.model);
    const none = Keys{ .values = @splat(null) };
    try std.testing.expectError(error.MissingKey, none.defaultProvider());
}

test "workspace router behaves like an additional provider" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const saved_router = provider_mod.additional_router;
    const saved_models = pricing.active_model_table;
    defer {
        provider_mod.additional_router = saved_router;
        pricing.active_model_table = saved_models;
    }
    provider_mod.additional_router = .{
        .id = "myrouter",
        .display_name = "My Router",
        .kind = .openai,
        .auth = .bearer,
        .url = "https://router.example.com/v1/chat/completions",
        .env_key = "MYROUTER_API_KEY",
        .default_model = "example/model",
        .catalog = .openai,
        .models_url = "https://router.example.com/v1/models",
    };
    const rows = [_]pricing.ModelInfo{
        .{ .provider = "myrouter", .name = "example/model", .context = 200_000 },
    };
    try std.testing.expect(pricing.activateProviderModels(arena_state.allocator(), "myrouter", &rows));

    var keys: Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("myrouter", "token", .session));
    try std.testing.expectEqualStrings("token", keys.get("myrouter").?);
    try std.testing.expectEqual(Keys.CredentialSource.session, keys.source("myrouter"));
    const explicit = try keys.providerById("myrouter", "example/model");
    try std.testing.expectEqualStrings("https://router.example.com/v1/chat/completions", explicit.url);
    try std.testing.expectEqualStrings("myrouter", (try keys.providerFor("example/model")).id);
    try std.testing.expectEqualStrings("myrouter", (try keys.defaultProvider()).id);
    var ids: [provider_specs.len + 1][]const u8 = undefined;
    const serving = provider_mod.catalogProvidersFor(&ids, "example/model");
    try std.testing.expectEqualStrings("myrouter", serving[0]);
}

test "codegraff Claude builds as the native Messages wire, bearer auth" {
    const keys: Keys = .{ .values = @splat("k") };
    const spec = provider_mod.specFor("codegraff").?;
    const p = keys.build(spec, "k", "claude-opus-5-5");
    try std.testing.expectEqual(Provider.Kind.anthropic, p.kind);
    try std.testing.expectEqual(Provider.Auth.bearer, p.auth);
    try std.testing.expectEqualStrings(@import("provider_codegraff.zig").messages_url, p.url);
    try std.testing.expectEqualStrings("claude-opus-5-5", p.model);
    const g = keys.build(spec, "k", "gpt-6-sol");
    try std.testing.expectEqual(Provider.Kind.responses, g.kind);
    const m = keys.build(spec, "k", "mimo-v2.6-pro");
    try std.testing.expectEqual(Provider.Kind.openai, m.kind);
    const switched = g.withModel("claude-sonnet-5-5");
    try std.testing.expectEqual(Provider.Kind.anthropic, switched.kind);
    try std.testing.expectEqualStrings(@import("provider_codegraff.zig").messages_url, switched.url);
}

test "chatgpt is a prefix alias for chatgpt-new; openai is not" {
    try std.testing.expectEqualStrings("chatgpt-new", provider_mod.canonicalId("chatgpt"));
    try std.testing.expectEqualStrings("chatgpt-new", provider_mod.canonicalId("ChatGPT"));
    try std.testing.expectEqualStrings("openai", provider_mod.canonicalId("openai"));
    try std.testing.expectEqualStrings("chatgpt-new", provider_mod.specFor("chatgpt").?.id);
    try std.testing.expectEqualStrings("chatgpt-new", provider_mod.specFor("CHATGPT").?.id);
    try std.testing.expectEqualStrings("openai", provider_mod.specFor("openai").?.id);
    try std.testing.expect(provider_mod.specFor("chatgptt") == null);

    var keys: Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("chatgpt", "plan-token", .login));
    try std.testing.expectEqualStrings("plan-token", keys.get("chatgpt-new").?);
    try std.testing.expectEqualStrings("plan-token", keys.get("chatgpt").?);
    try std.testing.expectEqual(Keys.CredentialSource.login, keys.source("ChatGPT"));
    const seated = try keys.providerById("chatgpt", "gpt-6.2-sol");
    try std.testing.expectEqualStrings("chatgpt-new", seated.id);
    try std.testing.expectEqualStrings("gpt-6.2-sol", seated.model);
}

test "a workspace router named chatgpt or codex is not the plan alias" {
    const saved = provider_mod.additional_router;
    defer provider_mod.additional_router = saved;
    const cases = [_]struct { id: []const u8, mixed: []const u8, upper: []const u8, other: []const u8, env: []const u8 }{
        .{ .id = "chatgpt", .mixed = "ChatGPT", .upper = "CHATGPT", .other = "codex", .env = "CHATGPT_API_KEY" },
        .{ .id = "codex", .mixed = "Codex", .upper = "CODEX", .other = "chatgpt", .env = "CODEX_API_KEY" },
    };
    for (cases) |case| {
        const base: provider_mod.ProviderSpec = .{
            .id = case.id,
            .display_name = "Workspace",
            .kind = .openai,
            .auth = .bearer,
            .url = "https://router.example/v1/chat/completions",
            .env_key = case.env,
            .default_model = "local-model",
            .catalog = .openai,
        };
        for ([_][]const u8{ case.id, case.mixed }) |spelling| {
            var spec = base;
            spec.id = spelling;
            provider_mod.additional_router = spec;
            try std.testing.expectEqualStrings(spelling, provider_mod.canonicalId(case.id));
            try std.testing.expectEqualStrings(spelling, provider_mod.canonicalId(case.mixed));
            try std.testing.expectEqualStrings("https://router.example/v1/chat/completions", provider_mod.specFor(case.id).?.url);
            try std.testing.expectEqualStrings("https://router.example/v1/chat/completions", provider_mod.specFor(case.upper).?.url);
            // The other built-in spelling still aliases to the plan.
            try std.testing.expectEqualStrings("chatgpt-new", provider_mod.canonicalId(case.other));
            try std.testing.expectEqualStrings("chatgpt-new", provider_mod.specFor(case.other).?.id);
            var keys: Keys = .{ .values = @splat(null) };
            try std.testing.expect(keys.set(case.id, "router-token", .session));
            try std.testing.expectEqualStrings("router-token", keys.get(case.mixed).?);
            try std.testing.expect(keys.get("chatgpt-new") == null);
            const seated = try keys.providerById(case.mixed, "local-model");
            try std.testing.expectEqualStrings(spelling, seated.id);
            try std.testing.expectEqualStrings("https://router.example/v1/chat/completions", seated.url);
        }
    }
}
