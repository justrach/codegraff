//! Credential discovery, live catalog loading, and startup model selection.
//! Split from startup.zig so the prompt/subcommand setup stays below the
//! repository's 600-line source ceiling.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const provider_mod = @import("provider.zig");
const keys_cli = @import("keys_cli.zig");
const oauth = @import("oauth.zig");
const credential_failover = @import("credential_failover.zig");
const pricing = @import("pricing.zig");
const models_cache = @import("models_cache.zig");
const catalog_selection = @import("catalog_selection.zig");
const router_catalog = @import("router_catalog.zig");
const subagent_selection = @import("subagent_selection.zig");
const serde = @import("serde.zig");

pub const ResolvedKeys = struct {
    keys: provider_mod.Keys,
    default_provider: provider_mod.Provider,
    stale_saved_model: ?[]const u8,
    preferred_provider: ?[]const u8,
    codex_account: ?[]const u8,
    model_catalog: models_cache.LazyCodexCatalog,
    stored_keys_loaded: bool,
};

/// A remembered provider/model is an exact user selection. A transient
/// catalog omission must not replace it with the provider default; the
/// backend can reject the selected model without silently changing routes.
pub fn savedProvider(keys: provider_mod.Keys, saved: serde.SavedModel) error{ UnknownProvider, MissingKey }!provider_mod.Provider {
    if (provider_mod.specFor(saved.pid) == null) return error.UnknownProvider;
    return keys.providerById(saved.pid, saved.model);
}

test "saved startup pair survives a transient catalog omission and reaches the request body" {
    const original = pricing.active_model_table;
    defer pricing.active_model_table = original;
    const only_astra = [_]pricing.ModelInfo{.{ .provider = "chatgpt-new", .name = "gpt-6-astra", .context = 272_000 }};
    pricing.active_model_table = &only_astra;
    try std.testing.expect(!pricing.providerModelInTable("chatgpt-new", "gpt-6-luna"));

    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("chatgpt-new", "test-token", .session));
    const selected = try savedProvider(keys, .{ .pid = "chatgpt-new", .model = "gpt-6-luna" });
    try std.testing.expectEqualStrings("chatgpt-new", selected.id);
    try std.testing.expectEqualStrings("gpt-6-luna", selected.model);
    // A pair saved under the old provider id reopens on the same seat (ADR 0400).
    const old_pair = try savedProvider(keys, .{ .pid = "codex", .model = "gpt-6-luna" });
    try std.testing.expectEqualStrings("chatgpt-new", old_pair.id);
    try std.testing.expectEqualStrings(selected.url, old_pair.url);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var agent = try @import("agent_request_body_responses.zig").testAgentFor(arena_state.allocator(), "chatgpt-new", .responses, "placeholder");
    agent.provider = selected;
    const body = try agent.buildBody(null, false, true, true);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-6-luna\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-6-astra\"") == null);
}

test "#1466 explicit account model survives an incomplete catalog on startup and ACP" {
    const original = pricing.active_model_table;
    defer pricing.active_model_table = original;
    const snapshot = [_]pricing.ModelInfo{.{ .provider = "codex", .name = "gpt-6-astra", .context = 272_000 }};
    pricing.active_model_table = &snapshot;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const providers = @import("providers.zig");
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    for (provider_mod.provider_specs) |spec| {
        if (spec.login == .api_key) continue;
        try std.testing.expect(keys.set(spec.id, "test-token", .session));
        const model = "future-account-model";
        const query = try std.fmt.allocPrint(arena, "{s}/{s}", .{ spec.id, model });
        const saved = try savedProvider(keys, .{ .pid = spec.id, .model = model });
        const selections = [_]provider_mod.Provider{
            (try qualifiedProvider(keys, query)).?,
            try providers.resolveProviderControlRequest(&keys, arena, spec.id, model, ""),
            try providers.resolveProviderControlRequest(&keys, arena, "", "", query),
        };
        for (selections) |selected| {
            try std.testing.expectEqualStrings(saved.id, selected.id);
            try std.testing.expectEqualStrings(saved.model, selected.model);
            try std.testing.expectEqual(saved.kind, selected.kind);
            if (std.mem.eql(u8, spec.id, "codex")) {
                var agent = try @import("agent_request_body_responses.zig").testAgentFor(arena, "codex", .responses, "placeholder");
                agent.provider = selected;
                const body = try agent.buildBody(null, false, true, true);
                defer std.testing.allocator.free(body);
                try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"future-account-model\"") != null);
            }
        }
    }
}

test "#1466 explicit account model still requires its own credential and nonempty model" {
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("codegraff", "unrelated-key", .session));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const providers = @import("providers.zig");
    try std.testing.expectError(error.MissingKey, qualifiedProvider(keys, "codex/future-account-model"));
    try std.testing.expectError(error.MissingKey, providers.resolveProviderControlRequest(&keys, arena, "codex", "future-account-model", ""));
    try std.testing.expectError(error.MissingKey, providers.resolveProviderControlRequest(&keys, arena, "", "", "codex/future-account-model"));
    try std.testing.expectError(error.UnknownModel, qualifiedProvider(keys, "codex/"));
    try std.testing.expectError(error.UnknownModel, qualifiedProvider(keys, "codex/ \t"));
    try std.testing.expectError(error.InvalidModel, providers.resolveProviderControlRequest(&keys, arena, "", "", "codex/"));
    try std.testing.expectError(error.InvalidProvider, providers.resolveProviderControlRequest(&keys, arena, "unknown-provider", "future-account-model", ""));
    try std.testing.expectError(error.InvalidModel, providers.resolveProviderControlRequest(&keys, arena, "", "future-account-model", ""));
    try std.testing.expectError(error.InvalidModel, providers.resolveProviderControlRequest(&keys, arena, "xiaomi", "future-account-model", ""));
}

test "saved startup pair does not borrow another provider credential" {
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("codegraff", "unrelated-key", .session));
    try std.testing.expectError(error.MissingKey, savedProvider(keys, .{ .pid = "codex", .model = "gpt-6-luna" }));
    try std.testing.expectError(error.UnknownProvider, savedProvider(keys, .{ .pid = "removed-provider", .model = "old-model" }));
}

fn explicitProvider(model_flag: ?[]const u8) ?[]const u8 {
    return catalog_selection.explicitProvider(model_flag orelse return null);
}

pub fn qualifiedProvider(keys: provider_mod.Keys, query: []const u8) error{ MissingKey, UnknownModel }!?provider_mod.Provider {
    const slash = std.mem.indexOfScalar(u8, query, '/') orelse return null;
    const pid = query[0..slash];
    const spec = provider_mod.specFor(pid) orelse return null;
    const model = query[slash + 1 ..];
    if (std.mem.trim(u8, model, " \t").len == 0) return error.UnknownModel;
    // Key first: a dynamic router's rows are only in the table once its
    // catalog loaded, which needs the key, so a missing credential would
    // otherwise surface as an unknown model.
    const p = try keys.providerById(spec.id, model);
    if (!keys_cli.isLocalUrl(spec.url) and !catalog_selection.acceptsExplicitModel(spec, model)) return error.UnknownModel;
    return p;
}

test "qualified startup model keeps its catalog provider and validates the exact row" {
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    for (provider_mod.provider_specs, &keys.values) |spec, *value| {
        if (std.mem.eql(u8, spec.id, "xiaomi") or std.mem.eql(u8, spec.id, "codegraff")) value.* = "test";
    }
    const direct = (try qualifiedProvider(keys, "xiaomi/mimo-v2.6-pro-ultraspeed")).?;
    try std.testing.expectEqualStrings("xiaomi", direct.id);
    try std.testing.expectEqualStrings("mimo-v2.6-pro-ultraspeed", direct.model);
    const gateway = (try qualifiedProvider(keys, "codegraff/mimo-v2.6-pro")).?;
    try std.testing.expectEqualStrings("codegraff", gateway.id);
    try std.testing.expectEqualStrings("mimo-v2.6-pro", gateway.model);
    try std.testing.expectError(error.UnknownModel, qualifiedProvider(keys, "xiaomi/not-a-real-model"));
    try std.testing.expectError(error.UnknownModel, qualifiedProvider(keys, "xiaomi/"));
    try std.testing.expect((try qualifiedProvider(keys, "mimo-v2.6-pro")) == null);
    for (provider_mod.provider_specs, &keys.values) |spec, *value| {
        if (std.mem.eql(u8, spec.id, "xiaomi")) value.* = null;
    }
    try std.testing.expectError(error.MissingKey, qualifiedProvider(keys, "xiaomi/mimo-v2.6-pro-ultraspeed"));
    // Keyless router whose catalog never loaded: report the credential, not the row.
    try std.testing.expectError(error.MissingKey, qualifiedProvider(keys, "openrouter/xiaomi/not-in-baked-table"));
}

test "chatgpt/ is the ChatGPT subscription route; openai/ stays the API key" {
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set("chatgpt-new", "plan-token", .login));
    try std.testing.expect(keys.set("openai", "sk-rejected", .stored));
    const plan = (try qualifiedProvider(keys, "chatgpt/gpt-6.2-sol")).?;
    try std.testing.expectEqualStrings("chatgpt-new", plan.id);
    try std.testing.expectEqualStrings("gpt-6.2-sol", plan.model);
    try std.testing.expectEqual(provider_mod.Keys.CredentialSource.login, plan.source);
    const cased = (try qualifiedProvider(keys, "ChatGPT/gpt-6.2-sol")).?;
    try std.testing.expectEqualStrings("chatgpt-new", cased.id);
    const api = (try qualifiedProvider(keys, "openai/gpt-6.2-sol")).?;
    try std.testing.expectEqualStrings("openai", api.id);
    try std.testing.expectEqual(provider_mod.Keys.CredentialSource.stored, api.source);
    try std.testing.expect((try qualifiedProvider(keys, "gpt-6.2-sol")) == null);
    try std.testing.expectError(error.UnknownModel, qualifiedProvider(keys, "chatgpt/"));
    var openai_only: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expect(openai_only.set("openai", "sk-rejected", .stored));
    try std.testing.expectError(error.MissingKey, qualifiedProvider(openai_only, "chatgpt/gpt-6.2-sol"));
}

/// Whether one stored credential can affect an explicit startup selection:
/// provider ids need one key; exact catalog models need only providers that
/// serve them (aliases/fuzzy retain the full scan); --subagent-provider (worker_hint) is
/// equally explicit — that provider WILL be used. pub only for startup_tests.zig (at cap).
pub fn storedKeyMayAffectSelection(provider_id: []const u8, model_flag: ?[]const u8, worker_hint: ?[]const u8) bool {
    const query = model_flag orelse return true;
    if (worker_hint) |h| if (std.mem.eql(u8, provider_id, h)) return true;
    if (explicitProvider(query)) |id| return std.mem.eql(u8, provider_id, id);
    if (std.mem.eql(u8, provider_id, "kimi") and pricing.kimiFamilyModel(query) != null) return true;
    if (pricing.modelInTable(query)) return pricing.providerModelInTable(provider_id, query);
    return true;
}

fn hasSelectiveStoredKeyScope(model_flag: ?[]const u8) bool {
    return if (model_flag) |query| explicitProvider(query) != null or pricing.modelInTable(query) else false;
}

pub fn startupStoredKeyScope(model_flag: ?[]const u8, selective: bool, worker_hint: ?[]const u8) keys_cli.StoredKeyScope {
    if (!selective) return .all;
    if (worker_hint == null) if (explicitProvider(model_flag)) |id| return .{ .provider = id };
    var mask: [provider_mod.provider_specs.len]bool = @splat(false);
    for (provider_mod.provider_specs, 0..) |spec, i|
        mask[i] = storedKeyMayAffectSelection(spec.id, model_flag, worker_hint);
    return .{ .mask = mask };
}

pub const resolveSubagentProvider = subagent_selection.resolveSubagentProvider;

test "ChatGPT plan catalog is in startup scope only when selection can observe it" {
    try std.testing.expectEqualStrings("deepseek", explicitProvider("deepseek").?);
    try std.testing.expect(explicitProvider("deepseek-v4-pro") == null);
    try std.testing.expect(explicitProvider(null) == null);
    try std.testing.expect(hasSelectiveStoredKeyScope("deepseek-v4-pro"));
    try std.testing.expect(storedKeyMayAffectSelection("codegraff", "deepseek-v4-pro", null));
    try std.testing.expect(storedKeyMayAffectSelection("deepseek", "deepseek-v4-pro", null));
    try std.testing.expect(!storedKeyMayAffectSelection("anthropic", "deepseek-v4-pro", null));
    try std.testing.expect(storedKeyMayAffectSelection("anthropic", "opus", null));
    try std.testing.expect(storedKeyMayAffectSelection("openai", null, null));
    const exact_scope = startupStoredKeyScope("deepseek-v4-pro", true, null);
    try std.testing.expect(exact_scope.includes(1, "codegraff"));
    try std.testing.expect(exact_scope.includes(2, "deepseek"));
    try std.testing.expect(!exact_scope.includes(0, "anthropic"));

    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    for (provider_mod.provider_specs, &keys.values) |spec, *value| {
        if (std.mem.eql(u8, spec.id, "deepseek") or std.mem.eql(u8, spec.id, "chatgpt-new")) value.* = "test";
    }

    try std.testing.expect(!catalog_selection.startupMayUse(keys, "chatgpt-new", "deepseek", null));
    try std.testing.expect(catalog_selection.startupMayUse(keys, "chatgpt-new", "chatgpt-new", null));
    try std.testing.expect(catalog_selection.startupMayUse(keys, "chatgpt-new", "future-account-rollout", null));
    try std.testing.expect(!catalog_selection.startupMayUse(keys, "chatgpt-new", null, .{ .pid = "deepseek", .model = "deepseek-v4-pro" }));
    try std.testing.expect(!catalog_selection.startupMayUse(keys, "chatgpt-new", null, null));

    for (provider_mod.provider_specs, &keys.values) |spec, *value| {
        if (std.mem.eql(u8, spec.id, "deepseek")) value.* = null;
    }
    try std.testing.expect(catalog_selection.startupMayUse(keys, "chatgpt-new", null, null));
    try std.testing.expect(catalog_selection.startupMayUse(keys, "chatgpt-new", null, .{ .pid = "deepseek", .model = "deepseek-v4-pro" }));

    for (provider_mod.provider_specs, &keys.values) |spec, *value| {
        if (std.mem.eql(u8, spec.id, "chatgpt-new")) value.* = null;
    }
    try std.testing.expect(!catalog_selection.startupMayUse(keys, "chatgpt-new", "chatgpt-new", null));
}

test "Kimi catalog loads at startup only when selection can observe it" {
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    for (provider_mod.provider_specs, &keys.values) |spec, *value| {
        if (std.mem.eql(u8, spec.id, "kimi") or std.mem.eql(u8, spec.id, "codegraff")) value.* = "token";
    }
    try std.testing.expect(storedKeyMayAffectSelection("kimi", "kimi-k3", null));
    try std.testing.expect(storedKeyMayAffectSelection("kimi", "kimi-k3.1-pro", null));
    try std.testing.expect(!catalog_selection.startupMayUse(keys, "kimi", "codegraff", null));
    try std.testing.expect(catalog_selection.startupMayUse(keys, "kimi", "kimi", null));
    try std.testing.expect(catalog_selection.startupMayUse(keys, "kimi", "k3", null));
    try std.testing.expect(catalog_selection.startupMayUse(keys, "kimi", "future-kimi-rollout", null));
    try std.testing.expect(!catalog_selection.startupMayUse(keys, "kimi", null, .{ .pid = "codegraff", .model = "deepseek-v4-pro" }));
    try std.testing.expect(catalog_selection.startupMayUse(keys, "kimi", null, .{ .pid = "kimi", .model = "k3" }));
}

/// Resolves API keys/credentials (env vars → codegraff/codex/kimi on-disk
/// logins → the `harness key set` store, env always wins — same precedence
/// as before) and picks the startup model (--model flag, else the
/// last-saved provider/model). Carved out of main()'s
/// former inline credential-loading block verbatim; fatals via
/// std.process.fatal exactly as that block did (no key found, or a bad
/// --model value).
pub fn resolveKeys(io: Io, gpa: Allocator, arena: Allocator, environ_map: anytype, model_flag: ?[]const u8, worker_provider_hint: ?[]const u8) !ResolvedKeys {
    return (try resolveKeysOptional(io, gpa, arena, environ_map, model_flag, worker_provider_hint)) orelse missingCredentials();
}

fn missingCredentials() noreturn {
    std.process.fatal(
        \\no API key found. quickest fixes:
        \\  graff login                         free codegraff key (device-code OAuth)
        \\  graff login chatgpt                 ChatGPT plan browser sign-in (also: openai, codex)
        \\  graff login anthropic               Claude subscription browser sign-in (also: ant)
        \\  graff key set <provider> <key>      store a key (macOS Keychain, else 0600 file)
        \\  graff login console                 Anthropic Console account (its workspace's API credits)
        \\  graff login claude-agent            your own Claude Code login, through `claude` (Claude Agent)
        \\  export ANTHROPIC_API_KEY=sk-ant-…   or CODEGRAFF/DEEPSEEK/OPENAI/MINIMAX/XIAOMI/KIMI/MOONSHOT/XAI/ZAI _API_KEY
    , .{});
}

/// The ACP bootstrap needs to distinguish "no credential yet" from startup
/// failures without manufacturing a provider. All successful resolution and
/// model-selection behavior is shared with resolveKeys above.
pub fn resolveKeysOptional(io: Io, gpa: Allocator, arena: Allocator, environ_map: anytype, model_flag: ?[]const u8, worker_provider_hint: ?[]const u8) !?ResolvedKeys {
    // GRAFF_CHATGPT_URL: chatgpt-new's Responses endpoint for localhost mocks,
    // read before Keys.build and the startup catalog load so neither goes live.
    if (environ_map.get("GRAFF_CHATGPT_URL")) |v| {
        if (v.len > 0) provider_mod.g_chatgpt_url_override = v;
    }
    var keys: provider_mod.Keys = .{ .values = undefined };
    for (provider_mod.provider_specs, &keys.values, &keys.sources) |spec, *value, *source| {
        value.* = environ_map.get(spec.env_key);
        source.* = if (value.* != null) .environment else .none;
    }
    if (provider_mod.additional_router) |spec| {
        keys.router_value = environ_map.get(spec.env_key);
        keys.router_source = if (keys.router_value != null) .environment else .none;
    }
    // Codegraff "login": if CODEGRAFF_API_KEY isn't set, pick up a key from
    // `harness login codegraff` (~/.simple-harness-codegraff.json) or graff's
    // own store (~/forge/.credentials.json) — read-only, env always wins.
    if (keys_cli.homeEnv(environ_map)) |home| {
        for (provider_mod.provider_specs, &keys.values, &keys.sources) |spec, *value, *source| {
            if (std.mem.eql(u8, spec.id, "codegraff") and value.* == null) {
                if (oauth.loadCodegraffKey(io, arena, home)) |key| {
                    value.* = key;
                    source.* = .login;
                }
            }
        }
    }
    // Codex "login": read the ChatGPT OAuth token from CODEX_HOME/auth.json
    // (default ~/.codex/auth.json, written by the Codex CLI) instead of an env
    // var. The same directory is used for native model-catalog discovery.
    var codex_account: ?[]const u8 = null;
    if (keys_cli.homeEnv(environ_map)) |home| {
        if (oauth.loadCodexAuthFrom(io, arena, oauth.codexHomeDir(arena, home) orelse "")) |auth| {
            for (provider_mod.provider_specs, &keys.values, &keys.sources) |spec, *value, *source| {
                if (std.mem.eql(u8, spec.id, "codex")) {
                    value.* = auth.token;
                    source.* = .login;
                }
            }
            keys.codex_account = auth.account;
            codex_account = auth.account;
        }
    }
    // Claude Agent (ADR 0309) is seated only once chosen: `graff login
    // claude-agent` or GRAFF_CLAUDE_AGENT=1. Its "key" is the `claude` to run.
    {
        const exe = @import("claude_agent_login.zig").enabled(io, arena, environ_map, keys_cli.homeEnv(environ_map) orelse "");
        for (provider_mod.provider_specs, &keys.values, &keys.sources) |spec, *value, *source| {
            if (!std.mem.eql(u8, spec.id, "claude-agent")) continue;
            value.* = exe;
            source.* = if (exe != null) .login else .none;
        }
    }
    const home = keys_cli.homeEnv(environ_map) orelse "";
    const saved_model: ?serde.SavedModel = if (model_flag == null and home.len != 0) serde.loadModel(io, arena, home) else null;
    const selection_query: ?[]const u8 = model_flag orelse if (saved_model) |s| s.pid else null;
    // #471: the kimi/xAI device logins outrank their env keys, and the metered
    // key is parked rather than dropped — credential_failover.preferPlan owns
    // that policy. #274: the gate stays here because only startup knows what
    // this invocation selected; a login refresh is a synchronous network call
    // no provider outside the selection should pay for.
    if (home.len != 0) {
        for (provider_mod.provider_specs, &keys.values, &keys.sources) |spec, *value, *source| {
            if (!storedKeyMayAffectSelection(spec.id, selection_query, worker_provider_hint)) continue;
            credential_failover.preferPlan(io, gpa, arena, home, spec, value, source);
        }
    }
    // An explicit provider, exact catalog model, or remembered saved_model
    // (#1859) can observe only its candidate providers. Load those stored keys
    // now; model/fallback/resume surfaces fill the rest on demand.
    // Anthropic Console sign-in (anthropic_profile.zig): a profile named by
    // ANTHROPIC_PROFILE outranks a stored key; the active one fills in after.
    const ap = @import("anthropic_profile.zig");
    if (keys.get("anthropic") == null) if (ap.load(io, arena, environ_map, home, true)) |t| {
        _ = keys.set("anthropic", t, .profile);
    };
    const selective_stored_keys = hasSelectiveStoredKeyScope(selection_query);
    var stored_keys_loaded = !selective_stored_keys;
    if (home.len != 0) {
        if (selective_stored_keys) {
            keys_cli.loadMissingStoredKeys(io, gpa, arena, home, &keys, startupStoredKeyScope(selection_query, true, worker_provider_hint));
            // Preserve the old diagnostics/fallback behavior when none of the
            // selective candidates (or the saved provider) has any credential:
            // only failed or stale-saved-model launches pay for the full scan.
            const saved_missing = if (saved_model) |s| keys.get(s.pid) == null else false;
            if (saved_missing or (keys.defaultProvider() catch null) == null) {
                for (provider_mod.provider_specs, &keys.values, &keys.sources) |spec, *value, *source| {
                    credential_failover.preferPlan(io, gpa, arena, home, spec, value, source);
                }
                keys_cli.loadMissingStoredKeys(io, gpa, arena, home, &keys, .all);
                stored_keys_loaded = true;
            }
        } else keys_cli.loadMissingStoredKeys(io, gpa, arena, home, &keys, .all);
    }
    if (stored_keys_loaded or storedKeyMayAffectSelection("anthropic", selection_query, worker_provider_hint)) {
        if (keys.get("anthropic") == null) {
            if (ap.load(io, arena, environ_map, home, false)) |t| _ = keys.set("anthropic", t, .profile);
        } else if (keys.source("anthropic") == .login and !credential_failover.standingBy("anthropic")) {
            // The Claude plan took the slot first; keep the Console sign-in in
            // reserve so a spent plan hands over instead of failing every turn.
            if (ap.load(io, arena, environ_map, home, false)) |t| credential_failover.parkBehindPlan("anthropic", .login, t, .profile);
        }
    }
    var model_catalog: models_cache.LazyCodexCatalog = .{ .codex_home = oauth.codexHomeDir(arena, home) orelse "" };
    // Dynamic Codex discovery is observable only when startup may select
    // Codex. Explicit/saved non-Codex launches defer the version subprocess,
    // native-cache parse, and possible refresh until a model surface needs it.
    // Codex-observable launches accept the local snapshot (even stale) without
    // network I/O; model surfaces go online via ensure() when they need it.
    if (catalog_selection.startupMayUse(keys, "codex", model_flag, saved_model)) {
        model_catalog.ensureCached(io, gpa, arena, home, keys.get("codex") orelse "", keys.codex_account);
        @import("catalog_refresh.zig").detachCodexIfStale(io, arena, home, model_catalog.codex_home, keys.get("codex") orelse "", keys.codex_account);
    }
    router_catalog.ensureForStartup(io, gpa, arena, home, keys, model_flag, saved_model, worker_provider_hint);
    if (home.len != 0) {
        // Apply the independent models.dev price/context overlay after routing
        // discovery. Provider-specific Codex windows remain authoritative.
        models_cache.loadOverlay(io, arena, home);
    }
    var default_provider = keys.defaultProvider() catch return null;
    var stale_saved_model: ?[]const u8 = null;
    var preferred_provider: ?[]const u8 = null;
    // `--model <name|provider|provider/model>` pins the startup model (same as /model).
    if (model_flag) |mname| pick: {
        if (provider_mod.specFor(mname)) |spec| {
            const model = pricing.providerDefaultModel(spec.id, spec.default_model);
            if (keys.providerById(spec.id, model)) |p| {
                default_provider = p;
                break :pick;
            } else |_| std.process.fatal("no key/login for provider '{s}' (--model)", .{mname});
        }
        // `/model provider/model` pins the route. Keep the same meaning at
        // startup, including ACP launches from a desktop model selection.
        if (qualifiedProvider(keys, mname)) |qualified| {
            if (qualified) |p| {
                default_provider = p;
                break :pick;
            }
        } else |err| switch (err) {
            error.UnknownModel => std.process.fatal("unknown --model '{s}' for its provider — run `graff models refresh` or see /models", .{mname}),
            error.MissingKey => std.process.fatal("no key/login for --model '{s}'", .{mname}),
        }
        const nm = pricing.resolveModelName(keys, mname) orelse std.process.fatal("unknown --model '{s}' — run `graff models refresh` or see /models", .{mname});
        default_provider = keys.providerFor(nm) catch {
            // #294: name the credential that actually needs repair. A Codex-only
            // model with an expired ~/.codex/auth.json used to be rerouted to the
            // gateway and surface as a CodeGraff error; now it fails here, so the
            // message must point at the right login rather than "see /models".
            var pbuf: [provider_mod.provider_specs.len + 1][]const u8 = undefined;
            const serving = provider_mod.catalogProvidersFor(&pbuf, nm);
            // The gateway also serves it: name that route too, since a gateway
            // user never set up the direct provider (#294 keeps the bare name
            // from switching to the gateway on its own).
            if (serving.len > 0 and keys.get("codegraff") != null and @import("pricing_gateway.zig").find(nm) != null) std.process.fatal(
                "'{s}' is served by {s}, which has no valid credential — run `graff login {s}`, or use your Codegraff sign-in with `--model codegraff/{s}`",
                .{ nm, serving[0], serving[0], nm },
            );
            if (serving.len > 0) std.process.fatal(
                "'{s}' is served by {s}, which has no valid credential — run `graff login {s}` or `graff key set {s} <key>`",
                .{ nm, serving[0], serving[0], serving[0] },
            );
            std.process.fatal("no key/login for --model '{s}' — see /models", .{mname});
        };
    } else if (saved_model) |saved| {
        preferred_provider = saved.pid;
        // A catalog omission alone must not change the selected model. When
        // its credential is gone, retain the preference and let the existing
        // cross-provider consent gate control the fallback session.
        default_provider = savedProvider(keys, saved) catch |err| switch (err) {
            error.UnknownProvider, error.MissingKey => fallback: {
                stale_saved_model = std.fmt.allocPrint(arena, "{s}/{s}", .{ saved.pid, saved.model }) catch saved.model;
                break :fallback default_provider;
            },
        };
    }
    return .{ .keys = @import("bench_priors.zig").noteKeysAtStartup(keys, io, arena, keys_cli.homeEnv(environ_map)), .default_provider = default_provider, .stale_saved_model = stale_saved_model, .preferred_provider = preferred_provider, .codex_account = codex_account, .model_catalog = model_catalog, .stored_keys_loaded = stored_keys_loaded };
}

test {
    _ = @import("anthropic_profile.zig");
}
