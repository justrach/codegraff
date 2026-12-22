//! The tests for router_catalog.zig, split into a sibling under the 600-line
//! ceiling (the same `*_tests.zig` shape engine_sink/providers already use).
//! They drive the real parser, cache document, and auth headers — nothing
//! here is a mock of the thing under test.

const std = @import("std");
const Value = std.json.Value;

const provider = @import("provider.zig");
const pricing = @import("pricing.zig");
const rc = @import("router_catalog.zig");

const parseModels = rc.parseModels;
const modelsUrl = rc.modelsUrl;
const dynamic = rc.dynamic;
const alwaysLive = rc.alwaysLive;
const catalogHeaders = rc.catalogHeaders;
const cacheDocument = rc.cacheDocument;
const pageUrl = rc.pageUrl;
const activate = rc.activate;

test "OpenAI catalog configuration carries its models endpoint" {
    const spec = provider.specFor("codegraff") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(provider.ProviderSpec.CatalogKind.openai, spec.catalog);
    try std.testing.expectEqualStrings("https://gateway.codegraff.com/v1/models", modelsUrl(spec));
    for (provider.provider_specs) |candidate| {
        if (candidate.catalog != .openai) continue;
        // `catalog` describes the MODEL-LIST shape, not the request wire: it
        // says /models answers with a `data`/`models` array this parser reads.
        // Google serves that list while talking Interactions for turns, so the
        // two are deliberately decoupled — only the endpoint is required.
        try std.testing.expect(candidate.models_url.len != 0);
    }
}

test "parseModels reads the ChatGPT plan's Codex-shaped list and skips hidden rows" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const snapshot = parseModels(state.allocator(), "chatgpt-new",
        \\{"models":[
        \\ {"slug":"gpt-6.1-sol","display_name":"GPT-6.1-Sol","visibility":"list","context_window":272000,"max_context_window":872000},
        \\ {"slug":"gpt-6.2-astra","display_name":"GPT-6.2-Astra","visibility":"list","context_window":272000,"max_context_window":872000},
        \\ {"slug":"gpt-reserve","display_name":"Reserve","visibility":"hide","context_window":272000}
        \\]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), snapshot.models.len);
    try std.testing.expectEqualStrings("chatgpt-new", snapshot.models[0].provider);
    try std.testing.expectEqualStrings("gpt-6.1-sol", snapshot.models[0].name);
    try std.testing.expectEqual(@as(u64, 272_000), snapshot.models[0].context);
    try std.testing.expectEqualStrings("gpt-6.2-astra", snapshot.models[1].name);
    try std.testing.expectEqual(@as(u64, 500_000), snapshot.models[1].context);
    const spec = provider.specFor("chatgpt-new") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("https://api.openai.com/v1/models?client_version=0.170.0", modelsUrl(spec));
}

test "ChatGPT catalog keeps the Astra fallback but honors live window limits without a client-version bump" {
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const spec = provider.specFor("chatgpt-new") orelse return error.TestUnexpectedResult;
    const without_astra = parseModels(arena, "chatgpt-new",
        \\{"models":[{"slug":"gpt-6.1-sol","visibility":"list","context_window":272000}]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(activate(arena, spec, without_astra.models));
    try std.testing.expect(pricing.providerModelInTable("chatgpt-new", "gpt-6.1-sol"));
    try std.testing.expect(pricing.providerModelInTable("chatgpt-new", "gpt-6.3-astra"));
    try std.testing.expectEqual(@as(u64, 500_000), pricing.contextFor("chatgpt-new", "gpt-6.3-astra"));
    try std.testing.expect(@import("service_tier.zig").supportsFast("chatgpt-new"));
    try std.testing.expect(!@import("service_tier.zig").supportsUltrafast("chatgpt-new", "gpt-6.3-astra"));

    const listed_astra = parseModels(arena, "chatgpt-new",
        \\{"models":[{"slug":"gpt-6.3-astra","visibility":"list","context_window":272000,"max_context_window":872000}]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 500_000), listed_astra.models[0].context);
    try std.testing.expect(activate(arena, spec, listed_astra.models));
    try std.testing.expectEqual(@as(u64, 500_000), pricing.modelInfoFor("chatgpt-new", "gpt-6.3-astra").?.context);
    try std.testing.expectEqual(@as(u64, 500_000), pricing.contextFor("chatgpt-new", "gpt-6.3-astra"));
    try std.testing.expect(!@import("service_tier.zig").supportsUltrafast("chatgpt-new", "gpt-6.3-astra"));
    const narrow = parseModels(arena, "chatgpt-new",
        \\{"models":[{"slug":"gpt-6.3-astra","visibility":"list","context_window":272000}]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 272_000), narrow.models[0].context);
    try std.testing.expect(activate(arena, spec, narrow.models));
    try std.testing.expectEqual(@as(u64, 272_000), pricing.contextFor("chatgpt-new", "gpt-6.3-astra"));
}

test "parseModels reads Vercel context_window and skips non-language types" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const snapshot = parseModels(state.allocator(), "vercel",
        \\{"object":"list","data":[
        \\ {"id":"alibaba/qwen3.8-27b","context_window":1000000,"type":"language","supported_parameters":["reasoning","tools"]},
        \\ {"id":"alibaba/wan-video","context_window":0,"type":"video"},
        \\ {"id":"openai/text-embedding-3-large","type":"embedding"},
        \\ {"id":"no-window","type":"language"}
        \\]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), snapshot.models.len);
    try std.testing.expectEqualStrings("alibaba/qwen3.8-27b", snapshot.models[0].name);
    try std.testing.expectEqual(@as(u64, 1_000_000), snapshot.models[0].context);
    try std.testing.expect(snapshot.models[0].supports_reasoning);
    try std.testing.expectEqualStrings("no-window", snapshot.models[1].name);
    try std.testing.expectEqual(pricing.default_context, snapshot.models[1].context);
}

test "parseModels accepts Xiaomi's context-less /v1/models rows and keeps the baked window" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const snapshot = parseModels(state.allocator(), "xiaomi",
        \\{"object":"list","data":[
        \\ {"id":"mimo-v2.6-pro","object":"model","owned_by":"xiaomi"},
        \\ {"id":"mimo-v2.6-flash","object":"model","owned_by":"xiaomi"}
        \\]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), snapshot.models.len);
    try std.testing.expectEqualStrings("mimo-v2.6-pro", snapshot.models[0].name);
    try std.testing.expectEqualStrings("xiaomi", snapshot.models[0].provider);
    try std.testing.expectEqual(@as(u64, 1_048_576), snapshot.models[0].context);
    try std.testing.expectEqual(@as(u64, 1_048_576), snapshot.models[1].context);
}

test "parseModels strips Google's models/ prefix and takes the window from the baked row" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    // Google's OpenAI-compat /models lists resource names and declares no window
    // at all, so the id must be bared for `--model gemini-3.8-flash` to match and
    // for bakedContext to find the 1M row.
    // Google's native list is `models`, not `data`, names each entry by its
    // resource name, and declares the window as inputTokenLimit — with
    // outputTokenLimit alongside it, which must never be read as the window.
    const snapshot = parseModels(state.allocator(), "google",
        \\{"models":[
        \\ {"name":"models/gemini-3.8-flash","inputTokenLimit":1048576,"outputTokenLimit":65536},
        \\ {"name":"models/not-in-the-baked-table"}
        \\]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), snapshot.models.len);
    try std.testing.expectEqualStrings("gemini-3.8-flash", snapshot.models[0].name);
    try std.testing.expectEqual(@as(u64, 1_048_576), snapshot.models[0].context);
    // An unlisted window falls back to the baked table, then to the default.
    try std.testing.expectEqualStrings("not-in-the-baked-table", snapshot.models[1].name);
    try std.testing.expectEqual(pricing.default_context, snapshot.models[1].context);
}

test "parseModels reads OpenRouter context_length and include_reasoning" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const snapshot = parseModels(state.allocator(), "openrouter",
        \\{"data":[
        \\ {"id":"anthropic/claude-sonnet-4.6","context_length":1000000,"supported_parameters":["tools","include_reasoning"]},
        \\ {"id":"openai/gpt-oss:free","context_length":131072}
        \\]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), snapshot.models.len);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.6", snapshot.models[0].name);
    try std.testing.expectEqual(@as(u64, 1_000_000), snapshot.models[0].context);
    try std.testing.expect(snapshot.models[0].supports_reasoning);
    try std.testing.expectEqualStrings("openai/gpt-oss:free", snapshot.models[1].name);
    try std.testing.expect(!snapshot.models[1].supports_reasoning);
}

test "parseModels is reusable for a newly configured router" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const snapshot = parseModels(state.allocator(), "new-router",
        \\{"object":"list","data":[
        \\ {"id":"glm-5.2","context_length":1000000,"supported_parameters":["reasoning","tools"]},
        \\ {"id":"openai/gpt-oss:free","context_length":131072},
        \\ {"id":"no-window"},
        \\ {"id":"glm-5.2","context_length":128000},
        \\ {"id":"bad id!","context_length":999}
        \\]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), snapshot.models.len);
    try std.testing.expectEqualStrings("new-router", snapshot.models[0].provider);
    try std.testing.expectEqual(@as(u64, 1_000_000), snapshot.models[0].context);
    try std.testing.expect(snapshot.models[0].supports_reasoning);
    try std.testing.expectEqualStrings("openai/gpt-oss:free", snapshot.models[1].name);
    try std.testing.expectEqual(pricing.default_context, snapshot.models[2].context);
}

test "oMLX is a local live-catalog seat whose first listed model is the default" {
    const spec = provider.specFor("omlx") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(provider.Provider.Kind.openai, spec.kind);
    try std.testing.expectEqual(provider.Provider.Auth.bearer, spec.auth);
    try std.testing.expectEqualStrings("http://127.0.0.1:8000/v1/chat/completions", spec.url);
    try std.testing.expectEqualStrings("OMLX_API_KEY", spec.env_key);
    try std.testing.expectEqual(provider.ProviderSpec.CatalogKind.openai, spec.catalog);
    try std.testing.expectEqualStrings("http://127.0.0.1:8000/v1/models", modelsUrl(spec));
    try std.testing.expect(spec.takes_effort);
    // Offline (no catalog yet) the default is the baked alias.
    try std.testing.expectEqualStrings("omlx", pricing.providerDefaultModel("omlx", spec.default_model));

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const snapshot = parseModels(state.allocator(), "omlx",
        \\{"object":"list","data":[
        \\ {"id":"Local-27B-4bit","object":"model","owned_by":"omlx","max_model_len":262144},
        \\ {"id":"Local-8B-4bit","object":"model","owned_by":"omlx"}
        \\]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 262_144), snapshot.models[0].context); // max_model_len read
    try std.testing.expectEqual(pricing.default_context, snapshot.models[1].context);

    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    try std.testing.expect(activate(state.allocator(), spec, snapshot.models));
    try std.testing.expectEqualStrings("Local-27B-4bit", pricing.providerDefaultModel("omlx", spec.default_model));
    try std.testing.expect(!pricing.providerModelInTable("omlx", "omlx")); // the live list replaced the alias
}

test "fireworks catalog is live and parses the AIP gateway shape" {
    const spec = provider.specFor("fireworks") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(provider.ProviderSpec.CatalogKind.openai, spec.catalog);
    try std.testing.expect(std.mem.indexOf(u8, modelsUrl(spec), "accounts/fireworks/models") != null);

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const snapshot = parseModels(state.allocator(), "fireworks",
        \\{"models":[
        \\ {"name":"accounts/fireworks/models/glm-5p2","displayName":"GLM 5.2","contextLength":1048576},
        \\ {"name":"accounts/fireworks/models/no-window"},
        \\ {"name":"accounts/fireworks/models/glm-5p2","contextLength":128000}
        \\],"nextPageToken":"tok-page-2","totalSize":3}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), snapshot.models.len); // the duplicate id drops
    try std.testing.expectEqualStrings("accounts/fireworks/models/glm-5p2", snapshot.models[0].name);
    try std.testing.expectEqual(@as(u64, 1_048_576), snapshot.models[0].context); // camelCase contextLength read
    try std.testing.expectEqual(pricing.default_context, snapshot.models[1].context); // omitted + no baked match → default
    try std.testing.expect(snapshot.has_more);
    try std.testing.expectEqualStrings("tok-page-2", snapshot.page_token.?);

    // The walk spells the cursor the gateway's way, not Anthropic's.
    const url = pageUrl(state.allocator(), modelsUrl(spec), .{ .page_token = "tok-page-2" }).?;
    try std.testing.expect(std.mem.indexOf(u8, url, "&pageToken=tok-page-2") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "after_id") == null);
}

test "parseModels round-trips the generic cache shape" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const snapshot = parseModels(state.allocator(), "router",
        \\{"fetched_at_ms":1700000000000,
        \\ "models":[{"name":"minimax-m3","context":1000000,"supports_reasoning":true}]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), snapshot.fetched_at_ms);
    try std.testing.expectEqualStrings("router", snapshot.models[0].provider);
    try std.testing.expect(snapshot.models[0].supports_reasoning);
}

test "cache document serializes every model name as valid JSON" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const spec = provider.specFor("codegraff") orelse return error.TestUnexpectedResult;
    const models = [_]pricing.ModelInfo{
        .{ .provider = spec.id, .name = "first", .context = 128_000 },
        .{ .provider = spec.id, .name = "quote\"model", .context = 256_000, .supports_reasoning = true },
    };
    const document = cacheDocument(std.testing.io, arena, spec, &models) orelse
        return error.TestUnexpectedResult;
    const value = try std.json.parseFromSliceLeaky(Value, arena, document, .{});
    const cached_models = value.object.get("models") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), cached_models.array.items.len);
    const second = cached_models.array.items[1].object;
    try std.testing.expectEqualStrings("quote\"model", second.get("name").?.string);
    try std.testing.expect(second.get("supports_reasoning").?.bool);
}

test "Anthropic catalog is live and authenticates like Messages" {
    const spec = provider.specFor("anthropic") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(provider.ProviderSpec.CatalogKind.anthropic, spec.catalog);
    try std.testing.expect(dynamic(spec));
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/models?limit=1000", modelsUrl(spec));
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var buf: [4]std.http.Header = undefined;
    const headers = catalogHeaders(state.allocator(), spec, "sk-test", .none, &buf) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), headers.len);
    try std.testing.expectEqualStrings("x-api-key", headers[1].name);
    try std.testing.expectEqualStrings("sk-test", headers[1].value);
    try std.testing.expectEqualStrings("anthropic-version", headers[2].name);
    // Bearer routers are unchanged by the x-api-key branch.
    const router = provider.specFor("codegraff") orelse return error.TestUnexpectedResult;
    const bearer = catalogHeaders(state.allocator(), router, "key", .none, &buf) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), bearer.len);
    try std.testing.expectEqualStrings("Authorization", bearer[1].name);
    // A goog_api_key provider lists models with its own key header.
    const google = provider.specFor("google") orelse return error.TestUnexpectedResult;
    const goog = catalogHeaders(state.allocator(), google, "g-key", .environment, &buf) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), goog.len);
    try std.testing.expectEqualStrings("x-goog-api-key", goog[1].name);
    try std.testing.expectEqualStrings("g-key", goog[1].value);
}

test "xAI catalog is live (grok-build parity: fetch /v1/models, never a baked-only list)" {
    const spec = provider.specFor("xai") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(provider.ProviderSpec.CatalogKind.openai, spec.catalog);
    try std.testing.expect(dynamic(spec));
    try std.testing.expect(alwaysLive(spec));
    try std.testing.expectEqualStrings("https://api.x.ai/v1/models", modelsUrl(spec));
    // API-key catalog GET: plain bearer. OAuth login: + X-XAI-Token-Auth.
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var buf: [4]std.http.Header = undefined;
    const headers = catalogHeaders(state.allocator(), spec, "xai-test", .environment, &buf) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), headers.len);
    try std.testing.expectEqualStrings("Authorization", headers[1].name);
    try std.testing.expectEqualStrings("Bearer xai-test", headers[1].value);
    const login_headers = catalogHeaders(state.allocator(), spec, "oauth-tok", .login, &buf) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), login_headers.len);
    try std.testing.expectEqualStrings("X-XAI-Token-Auth", login_headers[2].name);
    try std.testing.expectEqualStrings("xai-grok-cli", login_headers[2].value);
}

test "alwaysLive is xAI-only so other OpenAI routers keep the disk TTL" {
    try std.testing.expect(alwaysLive(provider.specFor("xai").?));
    try std.testing.expect(!alwaysLive(provider.specFor("codegraff").?));
    try std.testing.expect(!alwaysLive(provider.specFor("anthropic").?));
    try std.testing.expect(!alwaysLive(provider.specFor("fireworks").?));
}

test "xAI /v1/models rows inherit baked context windows" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    // xAI's list is the plain OpenAI shape (id only): a known id keeps its
    // baked window, a suffixed rollout of a known family inherits at the '-'
    // boundary, and an unknown family takes the conservative default.
    const snapshot = parseModels(state.allocator(), "xai",
        \\{"object":"list","data":[
        \\ {"id":"grok-4.3","object":"model","created":1,"owned_by":"xai"},
        \\ {"id":"grok-4.3-fast","object":"model","created":1,"owned_by":"xai"},
        \\ {"id":"grok-nova-9","object":"model","created":1,"owned_by":"xai"}
        \\]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), snapshot.models.len);
    try std.testing.expectEqual(@as(u64, 1_000_000), snapshot.models[0].context);
    try std.testing.expectEqual(@as(u64, 1_000_000), snapshot.models[1].context);
    try std.testing.expectEqual(pricing.default_context, snapshot.models[2].context);
}

test "Anthropic /v1/models rows inherit baked context windows" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    // A row declaring max_input_tokens uses it as the window — and never its
    // sibling max_tokens, which is the OUTPUT cap (128k on Opus 5). A row
    // without limits takes its alias family's baked window; an unknown family
    // falls back to the conservative default.
    const snapshot = parseModels(state.allocator(), "anthropic",
        \\{"data":[
        \\ {"type":"model","id":"claude-opus-5","display_name":"Claude Opus 5",
        \\  "max_input_tokens":1000000,"max_tokens":128000},
        \\ {"type":"model","id":"claude-opus-4-8-20260115","display_name":"Claude Opus 4.8"},
        \\ {"type":"model","id":"claude-haiku-4-5-20251001","display_name":"Claude Haiku 4.5"},
        \\ {"type":"model","id":"claude-nova-9","display_name":"Claude Nova 9"}
        \\],"has_more":false}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 4), snapshot.models.len);
    try std.testing.expectEqual(@as(u64, 1_000_000), snapshot.models[0].context);
    try std.testing.expectEqual(@as(u64, 1_000_000), snapshot.models[1].context);
    try std.testing.expectEqual(@as(u64, 200_000), snapshot.models[2].context);
    try std.testing.expectEqual(pricing.default_context, snapshot.models[3].context);
}

test "Anthropic discovery keeps the active slice 1:1 with the live list" {
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const spec = provider.specFor("anthropic") orelse return error.TestUnexpectedResult;
    const discovered = [_]pricing.ModelInfo{
        .{ .provider = "anthropic", .name = "claude-opus-5", .context = 1_000_000 },
        .{ .provider = "anthropic", .name = "claude-opus-4-8", .context = 1_000_000 },
    };
    try std.testing.expect(activate(state.allocator(), spec, &discovered));
    // Exactly the live rows — a baked row the API no longer lists is gone,
    // so the picker shows the official catalog and nothing else.
    var count: usize = 0;
    for (pricing.models()) |m| {
        if (std.mem.eql(u8, m.provider, "anthropic")) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(pricing.providerModelInTable("anthropic", "claude-opus-5"));
    try std.testing.expect(!pricing.providerModelInTable("anthropic", "claude-sonnet-4-5"));
    try std.testing.expectEqual(@as(u64, 1_000_000), pricing.contextFor("anthropic", "claude-opus-5"));
    // Other providers' slices are untouched.
    try std.testing.expect(pricing.providerModelInTable("codegraff", "claude-opus-4.8"));
}

test "Models-API cursor pagination is followed 1:1 with the docs" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // parseModels surfaces the after_id/has_more/last_id scheme (the Models
    // API does NOT use page/next_page — see "API overview → Pagination").
    const page = parseModels(arena, "anthropic",
        \\{"data":[{"type":"model","id":"claude-opus-5","max_input_tokens":1000000,"max_tokens":128000}],
        \\ "has_more":true,"first_id":"claude-opus-5","last_id":"claude-opus-5"}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(page.has_more);
    try std.testing.expectEqualStrings("claude-opus-5", page.last_id orelse return error.TestUnexpectedResult);
    // A final page reports has_more:false; the cache shape carries neither.
    const last = parseModels(arena, "anthropic",
        \\{"data":[{"id":"claude-haiku-4-5"}],"has_more":false,"last_id":"claude-haiku-4-5"}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!last.has_more);
    const cache = parseModels(arena, "anthropic",
        \\{"fetched_at_ms":1,"models":[{"name":"claude-opus-5","context":1000000}]}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!cache.has_more);
    try std.testing.expect(cache.last_id == null);
    // after_id joins the base URL's existing query string.
    try std.testing.expectEqualStrings(
        "https://api.anthropic.com/v1/models?limit=1000&after_id=claude-opus-5",
        pageUrl(arena, "https://api.anthropic.com/v1/models?limit=1000", .{ .after_id = "claude-opus-5" }) orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings(
        "https://example.com/models?after_id=m1",
        pageUrl(arena, "https://example.com/models", .{ .after_id = "m1" }) orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings("base", pageUrl(arena, "base", null) orelse return error.TestUnexpectedResult);
}

test "catalog HTTP/1.1 keeps auth, cursor pagination, and a valid prefix after a failed page" {
    const io = std.testing.io;
    var address = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try std.Io.net.IpAddress.listen(&address, io, .{});
    defer server.deinit(io);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, serveCatalogPages, .{ io, &server });
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var spec = provider.specFor("anthropic") orelse return error.TestUnexpectedResult;
    spec.models_url = try std.fmt.allocPrint(state.allocator(), "http://127.0.0.1:{d}/v1/models?limit=1000", .{server.socket.address.getPort()});
    const complete = rc.fetch(io, std.testing.allocator, state.allocator(), "", spec, "test-key", .environment) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), complete.models.len);
    try std.testing.expectEqualStrings("first", complete.models[0].name);
    try std.testing.expectEqualStrings("second", complete.models[1].name);
    const prefix = rc.fetch(io, std.testing.allocator, state.allocator(), "", spec, "test-key", .environment) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), prefix.models.len);
    try std.testing.expectEqualStrings("first", prefix.models[0].name);
    const retried = rc.fetch(io, std.testing.allocator, state.allocator(), "", spec, "test-key", .environment) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), retried.models.len);
    try std.testing.expectEqualStrings("second", retried.models[1].name);
}

fn serveCatalogPages(io: std.Io, server: *std.Io.net.Server) void {
    const first = "{\"data\":[{\"id\":\"first\"}],\"has_more\":true,\"last_id\":\"first\"}";
    const second = "{\"data\":[{\"id\":\"second\"}],\"has_more\":false}";
    var i: usize = 0;
    while (i < 6) {
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = std.Io.net.Stream.Reader.init(stream, io, &read_buffer);
        const line = (reader.interface.takeDelimiter('\n') catch return) orelse return;
        // #1303: another local process can probe a fresh loopback listener;
        // only the catalog's own GETs are pages.
        if (!std.mem.startsWith(u8, line, "GET /v1/models")) continue;
        const expected = if (i % 2 == 0) "GET /v1/models?limit=1000 HTTP/1.1\r" else "GET /v1/models?limit=1000&after_id=first HTTP/1.1\r";
        if (!std.mem.eql(u8, line, expected)) return;
        var key = false;
        var version = false;
        while (reader.interface.takeDelimiter('\n') catch null) |header| {
            if (std.ascii.eqlIgnoreCase(header, "x-api-key: test-key\r")) key = true;
            if (std.ascii.eqlIgnoreCase(header, "anthropic-version: " ++ @import("main.zig").anthropic_version ++ "\r")) version = true;
            if (std.mem.eql(u8, header, "\r") or header.len == 0) break;
        }
        if (!key or !version) return;
        const body = if (i % 2 == 1) second else first;
        var write_buffer: [4096]u8 = undefined;
        var writer = std.Io.net.Stream.Writer.init(stream, io, &write_buffer);
        writer.interface.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ if (i == 3) "500 Error" else "200 OK", body.len, body }) catch return;
        writer.interface.flush() catch return;
        i += 1;
    }
}

test "router discovery replaces only its provider slice" {
    const saved = pricing.active_model_table;
    defer pricing.active_model_table = saved;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const discovered = [_]pricing.ModelInfo{
        .{ .provider = "codegraff", .name = "kimi-k3", .context = 1_048_576 },
    };
    try std.testing.expect(pricing.activateProviderModels(state.allocator(), "codegraff", &discovered));
    try std.testing.expect(pricing.providerModelInTable("codegraff", "kimi-k3"));
    try std.testing.expect(!pricing.providerModelInTable("codegraff", "claude-opus-4.8"));
    try std.testing.expect(pricing.providerModelInTable("anthropic", "claude-opus-4-8"));
    try std.testing.expect(pricing.providerModelInTable("chatgpt-new", "gpt-6-sol"));
}

test "startup catalog loads detach a cold cache and batch only what --model needs" {
    const src = @embedFile("router_catalog_boot.zig");
    const start = std.mem.indexOf(u8, src, "pub fn ensureForStartup") orelse return error.TestUnexpectedResult;
    const end = std.mem.indexOfPos(u8, src, start, "\nfn startSpec") orelse return error.TestUnexpectedResult;
    const body = src[start..end];
    // Boot never awaits a catalog GET: one batch, one budget, then the cache.
    try std.testing.expect(std.mem.indexOf(u8, body, "startKimi(io, &batch") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "batch.wait(io, catalog_bounded.startup_budget)") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, ".await(io)") == null);
    try std.testing.expect(std.mem.indexOf(u8, src, "if (rc.cacheNeedsRevalidate(io, arena, home, spec))") != null);
    try std.testing.expect(std.mem.indexOf(u8, src, "catalog_bounded.detach(job") != null);
    // ADR 0340: only a --model the baked rows cannot resolve joins the batch.
    try std.testing.expect(std.mem.indexOf(u8, src, "if (needsLiveRows(spec.id, model_flag)) return batch.spawn(job") != null);
}

// ── provider.zig routing tests parked here under its 600-line ceiling ──────

test "providerFor (#377): family-prefixed spelling routes to the direct provider, not the gateway" {
    // kimi's catalog row is `k3`; gateways catalog the same model as `kimi-k3`.
    // The prefixed spelling must seat the keyed direct provider on its NATIVE
    // name — before this fix it fell through to the codegraff gateway and a
    // flat-rate subscription silently became metered/licensed usage.
    const Keys = provider.Keys;
    const all = Keys{ .values = @splat("k") };
    const p = try all.providerFor("kimi-k3");
    try std.testing.expectEqualStrings("kimi", p.id);
    try std.testing.expectEqualStrings("k3", p.model);
    // Exact catalog names keep absolute priority over the family alias.
    try std.testing.expectEqualStrings("gpt-6-sol", (try all.providerFor("gpt-6-sol")).model);
    // Without the kimi credential, Moonshot's platform id `kimi-k3` is an
    // exact catalog row — not the gateway.
    var values: [provider.provider_specs.len]?[]const u8 = @splat("k");
    for (provider.provider_specs, 0..) |spec, i| {
        if (std.mem.eql(u8, spec.id, "kimi")) values[i] = null;
    }
    const no_kimi = Keys{ .values = values };
    const moon = try no_kimi.providerFor("kimi-k3");
    try std.testing.expectEqualStrings("moonshot", moon.id);
    try std.testing.expectEqualStrings("kimi-k3", moon.model);
}

test "providerFor: moonshot-only kimi-k3 stays on api.moonshot.ai" {
    const Keys = provider.Keys;
    var values: [provider.provider_specs.len]?[]const u8 = @splat(null);
    for (provider.provider_specs, 0..) |spec, i| {
        if (std.mem.eql(u8, spec.id, "moonshot")) values[i] = "k";
    }
    const moonshot_only = Keys{ .values = values };
    const p = try moonshot_only.providerFor("kimi-k3");
    try std.testing.expectEqualStrings("moonshot", p.id);
    try std.testing.expectEqualStrings("kimi-k3", p.model);
}

test "xAI defaults to the Responses wire; GRAFF_XAI_WIRE=chat opts out (#502)" {
    const Keys = provider.Keys;
    const Provider = provider.Provider;
    const all = Keys{ .values = @splat("k") };
    const saved = provider.g_xai_responses;
    defer provider.g_xai_responses = saved;
    // The compiled-in default IS the responses wire — a regression here means
    // grok silently loses WS turns and structured outputs.
    try std.testing.expect(provider.g_xai_responses);
    // GRAFF_XAI_WIRE=chat (any non-"responses" value) restores chat completions.
    provider.g_xai_responses = false;
    const chat = try all.providerById("xai", "grok-4.3");
    try std.testing.expectEqual(Provider.Kind.openai, chat.kind);
    try std.testing.expect(chat.serverCompactUrl() == null); // chat wire: no blob replay path
    provider.g_xai_responses = true;
    const resp = try all.providerById("xai", "grok-4.3");
    try std.testing.expectEqual(Provider.Kind.responses, resp.kind);
    try std.testing.expectEqualStrings(provider.xai_responses_url, resp.url);
    try std.testing.expect(resp.serverCompactUrl() == null); // client summarizer, not xAI's blob
    // withModel keeps the wire choice.
    const moved = resp.withModel("grok-4.6");
    try std.testing.expectEqual(Provider.Kind.responses, moved.kind);
    try std.testing.expectEqualStrings(provider.xai_responses_url, moved.url);
    // The ChatGPT plan keeps in-stream compaction — never the explicit endpoint.
    const plan = try all.providerById("chatgpt-new", "gpt-6-sol");
    try std.testing.expect(plan.serverCompactUrl() == null);
    // every other provider is untouched by the knob: openai keeps its native
    // Responses wire (default since v0.0.250) and its own endpoint.
    const oai = try all.providerById("openai", "gpt-6-sol");
    try std.testing.expectEqual(Provider.Kind.responses, oai.kind);
    try std.testing.expect(std.mem.indexOf(u8, oai.url, "api.openai.com") != null);
}

test "GRAFF_CHATGPT_URL keeps chatgpt-new discovery on the override origin" {
    const saved = provider.g_chatgpt_url_override;
    defer provider.g_chatgpt_url_override = saved;
    const spec = provider.specFor("chatgpt-new").?;
    provider.g_chatgpt_url_override = null;
    try std.testing.expectEqualStrings(spec.models_url, modelsUrl(spec));
    provider.g_chatgpt_url_override = "http://127.0.0.1:4321/v1/responses";
    try std.testing.expectEqualStrings("http://127.0.0.1:4321/v1/models", modelsUrl(spec));
    // The old `codex` name is the same sign-in, so it follows the override too (ADR 0400)…
    try std.testing.expectEqualStrings("http://127.0.0.1:4321/v1/models", modelsUrl(provider.specFor("codex").?));
    // …while the OpenAI API-key route on the same host never does.
    try std.testing.expect(std.mem.indexOf(u8, modelsUrl(provider.specFor("openai").?), "127.0.0.1") == null);
}
