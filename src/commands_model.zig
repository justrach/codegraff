//! Model/provider/thinking slash commands (600-line goal, #123).

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const ansi = @import("ansi.zig");
const style = &ansi.style;
const main_mod = @import("main.zig");
const agent_mod = @import("agent.zig");
const provider_mod = @import("provider.zig");
const Agent = agent_mod.Agent;
const Keys = provider_mod.Keys;
const storeKey = keys_cli.storeKey;
const repl_glue = @import("repl_glue.zig");
const saveThinkingSettings = repl_glue.saveThinkingSettings;
const keys_cli = @import("keys_cli.zig");
const isLocalUrl = keys_cli.isLocalUrl;
const openAiModelsUrl = keys_cli.openAiModelsUrl;
const fetchOpenAIModels = keys_cli.fetchOpenAIModels;
const harness_version = main_mod.harness_version;

const pricing = @import("pricing.zig");
const kimi_catalog = @import("kimi_catalog.zig");
const resolveModelName = pricing.resolveModelName;
const pickers = @import("pickers.zig");
const modelPicker = pickers.modelPicker;
const PickItem = pickers.PickItem;
const listPicker = pickers.listPicker;
const pickUltracodeMode = pickers.pickUltracodeMode;
const reloadLoginKey = pickers.reloadLoginKey;
const offerProviderAuth = pickers.offerProviderAuth;

const providers = @import("providers.zig");
const switchProvider = providers.switchProvider;
const fallback_config = @import("fallback_config.zig");
const serde = @import("serde.zig");
const oauth = @import("oauth.zig");
const images_command = @import("images_command.zig");
const images = @import("images.zig");

const vision = @import("vision.zig");
const stageImagePath = vision.stageImagePath;
const commands_paste = @import("commands_paste.zig");

fn providerKnown(id: []const u8) bool {
    return provider_mod.specFor(id) != null;
}

fn showFallback(root: *Agent, arena: Allocator, out: *Io.Writer) !void {
    const saved = serde.loadModel(root.io, arena, root.home);
    try out.print("current: {s} via {s}{s}\n", .{ root.provider.model, root.provider.id, if (root.fallback_active) " (temporary fallback)" else "" });
    if (saved) |preferred| try out.print("saved default: {s} via {s}\n", .{ preferred.model, preferred.pid });
    if (root.fallback_allow.len == 0) {
        try out.writeAll("cross-provider fallback: off (same-provider rollout replacement remains allowed)\n");
    } else {
        try out.writeAll("cross-provider fallback allowed:");
        for (root.fallback_allow) |id| try out.print(" {s}", .{id});
        try out.writeByte('\n');
    }
    if (root.fallback_blocked) try out.print("{s}blocked: allow {s} with /fallback allow {s}, or choose /model{s}\n", .{ style.yellow, root.provider.id, root.provider.id, style.reset });
    try out.writeAll("manage: /fallback allow <provider> · remove <provider> · off\n");
    try out.flush();
}

fn handleFallback(root: *Agent, arena: Allocator, line: []const u8, out: *Io.Writer) !bool {
    if (!std.mem.eql(u8, line, "/fallback") and !std.mem.startsWith(u8, line, "/fallback ")) return false;
    const rest = std.mem.trim(u8, line["/fallback".len..], " \t");
    if (rest.len == 0) {
        try showFallback(root, arena, out);
        return true;
    }
    if (std.mem.eql(u8, rest, "off")) {
        root.fallback_allow = &.{};
        _ = fallback_config.save(root.io, root.gpa, root.fallback_allow);
        try showFallback(root, arena, out);
        return true;
    }
    var words = std.mem.tokenizeAny(u8, rest, " \t");
    const action = words.next() orelse "";
    const id = words.next() orelse {
        try out.writeAll("usage: /fallback allow|remove <provider>  |  /fallback off\n");
        try out.flush();
        return true;
    };
    if ((!std.mem.eql(u8, action, "allow") and !std.mem.eql(u8, action, "remove")) or !providerKnown(id)) {
        try out.print("unknown fallback action/provider — use /fallback allow|remove <provider>; provider '{s}' must appear in /models\n", .{id});
        try out.flush();
        return true;
    }
    var updated: std.ArrayList([]const u8) = .empty;
    for (root.fallback_allow) |existing| {
        if (std.mem.eql(u8, action, "remove") and std.mem.eql(u8, existing, id)) continue;
        updated.append(arena, existing) catch {};
    }
    if (std.mem.eql(u8, action, "allow") and !fallback_config.contains(updated.items, id)) updated.append(arena, try arena.dupe(u8, id)) catch {};
    root.fallback_allow = updated.toOwnedSlice(arena) catch updated.items;
    const saved = fallback_config.save(root.io, root.gpa, root.fallback_allow);
    if (std.mem.eql(u8, action, "allow") and std.mem.eql(u8, id, root.provider.id)) root.fallback_blocked = false;
    if (!saved) try out.print("{s}warning: fallback setting is active now but was not persisted{s}\n", .{ style.yellow, style.reset });
    try showFallback(root, arena, out);
    return true;
}

/// Try to handle a model/provider/thinking slash command. Returns false (line
/// unhandled) if `line` doesn't match any command in this file.
pub fn tryHandle(root: *Agent, keys: *Keys, arena: Allocator, line: []const u8, out: *Io.Writer) !bool {
    if (try handleFallback(root, arena, line, out)) return true;
    if (std.mem.startsWith(u8, line, "/model") and !std.mem.startsWith(u8, line, "/models")) {
        root.ensureStoredKeys(keys);
        const arg = std.mem.trim(u8, line["/model".len..], " \t");
        providers.ensureModelQueryCatalogs(root, keys.*, arg);
        if (arg.len == 0) {
            @import("gateway_picker_catalog.zig").refresh(root.io, root.arena, root.home, keys.*);
            if (main_mod.use_color) { // interactive TTY → fuzzy picker
                if (modelPicker(root, keys, arena, out)) |idx| {
                    const m = pricing.models()[idx];
                    const provider = keys.providerById(m.provider, m.name) catch {
                        try offerProviderAuth(root, keys, arena, out, m.provider, m.name, false);
                        return true;
                    };
                    try switchProvider(root, arena, provider, out);
                }
                return true;
            }
            try out.print("current model: {s}{s}{s} via {s}\n", .{ style.accent, root.provider.model, style.reset, root.provider.id });
            try out.writeAll("switch with /model <name> or /model <provider>:\n");
            for (0..provider_mod.specCount()) |i| {
                const spec = provider_mod.specAt(i).?;
                const keyed = keys.get(spec.id) != null;
                const default_model = pricing.providerDefaultModel(spec.id, spec.default_model);
                try out.print("  {s} {s:<10}{s}  default {s}\n", .{
                    if (keyed) "✓" else "·",
                    spec.id,
                    if (keyed) "" else "  (no key)",
                    default_model,
                });
            }
            try out.print("{s}add a key now:  /key <provider> <key>   ·   full model list: /models{s}\n", .{ style.dim, style.reset });
            try out.flush();
            return true;
        }
        // `/model <provider> <model>` or `/model <provider>/<model>`: pin a
        // model to a SPECIFIC provider (`/model chatgpt gpt-6.2-sol` is the
        // ChatGPT plan; `/model openai gpt-6.2-sol` is the API-key route).
        if (std.mem.indexOfAny(u8, arg, " /\t")) |i| {
            const pid = arg[0..i];
            const mdl = std.mem.trim(u8, arg[i + 1 ..], " \t");
            if (provider_mod.specFor(pid)) |spec| {
                if (mdl.len == 0) return true;
                if (!isLocalUrl(spec.url) and !@import("catalog_selection.zig").acceptsExplicitModel(spec, mdl)) {
                    try out.print("unknown model '{s}' for {s} — choose /model, or run `graff models refresh` first\n", .{ mdl, pid });
                    try out.flush();
                    return true;
                }
                const m = try arena.dupe(u8, mdl);
                const provider = keys.providerById(spec.id, m) catch {
                    try offerProviderAuth(root, keys, arena, out, spec.id, m, false);
                    return true;
                };
                try switchProvider(root, arena, provider, out);
                return true;
            }
        }
        // If the query names a provider (e.g. "openai"), switch to THAT
        // provider on its default model — not the priority router's pick.
        if (provider_mod.specFor(arg)) |spec| {
            // Local OpenAI-compatible servers (LM Studio :1234, mlx-lm :8080) serve a
            // live, user-loaded model set — list what's actually there instead of a
            // baked default. One loaded → switch straight to it; many → list to pick.
            if (isLocalUrl(spec.url)) {
                const key = keys.get(spec.id) orelse {
                    try offerProviderAuth(root, keys, arena, out, spec.id, pricing.providerDefaultModel(spec.id, spec.default_model), true);
                    return true;
                };
                const murl = openAiModelsUrl(arena, spec.url);
                const models = fetchOpenAIModels(root.io, root.gpa, arena, murl, key);
                if (models.len == 0) {
                    try out.print("{s}{s}: no models at {s} — start the server and load a model{s}\n", .{ style.yellow, spec.id, murl, style.reset });
                    try out.flush();
                    return true;
                }
                if (models.len == 1) {
                    try switchProvider(root, arena, keys.build(spec, key, try arena.dupe(u8, models[0])), out);
                    return true;
                }
                try out.print("{s}{s} models{s} — pick with {s}/model {s} <id>{s}:\n", .{ style.bold, spec.id, style.reset, style.accent, spec.id, style.reset });
                for (models) |id| try out.print("  {s}{s}{s}\n", .{ style.accent, id, style.reset });
                try out.flush();
                return true;
            }
            const default_model = pricing.providerDefaultModel(spec.id, spec.default_model);
            const provider = keys.providerById(spec.id, default_model) catch {
                try offerProviderAuth(root, keys, arena, out, spec.id, default_model, true);
                return true;
            };
            try switchProvider(root, arena, provider, out);
            return true;
        }
        const resolved = resolveModelName(keys.*, arg) orelse {
            try out.print("unknown model '{s}' — choose /model, or run `graff models refresh` first; preference unchanged\n", .{arg});
            try out.flush();
            return true;
        };
        const name = try arena.dupe(u8, resolved);
        const provider = keys.providerFor(name) catch {
            for (pricing.models()) |mt| if (std.mem.eql(u8, mt.name, name)) {
                try offerProviderAuth(root, keys, arena, out, mt.provider, name, false);
                return true;
            };
            try out.writeAll("no API key for any provider serving that model — see /models, or add one with /key <provider> <key>\n");
            try out.flush();
            return true;
        };
        try switchProvider(root, arena, provider, out);
        return true;
    }
    if (std.mem.eql(u8, line, "/compact")) {
        // #1620: every failure says so here. A propagated error ended the REPL
        // loop, and the exit save then printed "session saved" over a history
        // compaction never touched.
        const was_degraded = root.compact_pin_degraded;
        if (root.manualCompact()) |_| {
            root.reclaimMessages();
        } else |err| {
            const announced = err == error.ActivePromptPinned and !was_degraded and root.compact_pin_degraded;
            if (compactFailureText(err, announced)) |text| {
                try out.print("{s}[{s}]{s}\n", .{ style.dim, text, style.reset });
                try out.flush();
            }
        }
        return true;
    }
    if (try @import("commands_edit.zig").tryHandle(root, line, out)) return true;
    if (try @import("service_tier.zig").tryHandleCommand(root, line, out)) return true;
    if (std.mem.eql(u8, line, "/thinking") or std.mem.eql(u8, line, "/thinking on") or std.mem.eql(u8, line, "/thinking off")) {
        root.show_thinking = if (std.mem.eql(u8, line, "/thinking on")) true else if (std.mem.eql(u8, line, "/thinking off")) false else !root.show_thinking;
        const saved = saveThinkingSettings(root.io, root.gpa, root.reasoning, null, root.ultracode_mode, root.show_thinking, root.ai_title);
        try out.print("thinking: {s} ({s}){s}\n", .{
            if (root.show_thinking) "shown" else "collapsed",
            if (root.show_thinking) "stream reasoning live" else "spinner only",
            if (saved) "" else " (not persisted)",
        });
        try out.flush();
        return true;
    }
    if (std.mem.eql(u8, line, "/title") or std.mem.eql(u8, line, "/title on") or std.mem.eql(u8, line, "/title off")) {
        const was_on = root.ai_title;
        root.ai_title = if (std.mem.eql(u8, line, "/title on")) true else if (std.mem.eql(u8, line, "/title off")) false else !root.ai_title;
        if (was_on and !root.ai_title) root.title_generation +%= 1;
        const saved = saveThinkingSettings(root.io, root.gpa, root.reasoning, null, root.ultracode_mode, root.show_thinking, root.ai_title);
        try out.print("AI session title: {s} ({s}){s}\n", .{
            if (root.ai_title) "on" else "off",
            if (root.ai_title) "name the tab from your first prompt" else "use the prompt text verbatim",
            if (saved) "" else " (not persisted)",
        });
        try out.flush();
        return true;
    }
    if (std.mem.eql(u8, line, "/ultracode") or std.mem.startsWith(u8, line, "/ultracode ")) {
        const arg = std.mem.trim(u8, line["/ultracode".len..], " \t\r\n");
        const next = if (arg.len == 0) blk: {
            if (main_mod.use_color and root.in != null) {
                break :blk pickUltracodeMode(root, arena, out) orelse return true;
            }
            try out.writeAll("usage: /ultracode on|off\n");
            try out.flush();
            return true;
        } else if (std.mem.eql(u8, arg, "on"))
            true
        else if (std.mem.eql(u8, arg, "off"))
            false
        else {
            try out.writeAll("usage: /ultracode on|off\n");
            try out.flush();
            return true;
        };
        root.ultracode_mode = next;
        @import("prompt_cache_hud.zig").noteBust(.mode);
        const saved = saveThinkingSettings(root.io, root.gpa, root.reasoning, null, root.ultracode_mode, root.show_thinking, root.ai_title);
        try out.print("ultracode mode: {s}{s}\n", .{ if (root.ultracode_mode) "on" else "off", if (saved) "" else " (not persisted)" });
        try out.flush();
        return true;
    }
    if (try @import("commands_effort.zig").handle(root, arena, line, out)) return true;
    if (try @import("compact_at.zig").handle(root, line, out)) return true;
    if (try @import("commands_orchestrator.zig").handle(root, arena, line, out)) return true;
    if (try @import("commands_unharnessed.zig").handle(root, arena, line, out)) return true;
    if (std.mem.startsWith(u8, line, "/keepcontext")) {
        const arg = std.mem.trim(u8, line["/keepcontext".len..], " \t");
        if (std.mem.eql(u8, arg, "on")) {
            root.keep_context = true;
        } else if (std.mem.eql(u8, arg, "off")) {
            root.keep_context = false;
        } else root.keep_context = !root.keep_context; // bare: toggle
        try out.print("keep-context across model switches: {s} — {s}\n", .{
            if (root.keep_context) "ON" else "off",
            if (root.keep_context) "a wire-format switch (e.g. → claude) translates & keeps the dialogue" else "a wire-format switch clears history",
        });
        try out.flush();
        return true;
    }
    if (std.mem.startsWith(u8, line, "/key")) {
        root.ensureStoredKeys(keys);
        const rest = std.mem.trim(u8, line["/key".len..], " \t");
        if (rest.len == 0) { // show key status + how to add
            try out.writeAll("API keys (✓ = set via env / Keychain / login):\n");
            for (0..provider_mod.specCount()) |i| {
                const spec = provider_mod.specAt(i).?;
                try out.print("  {s} {s:<10}  {s}\n", .{ if (keys.get(spec.id) != null) "✓" else "·", spec.id, spec.env_key });
            }
            try out.print("{s}add one:  /key <provider> <key>   (used now + saved to the macOS Keychain){s}\n", .{ style.dim, style.reset });
            try out.flush();
            return true;
        }
        const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse {
            try out.writeAll("usage: /key <provider> <key>\n");
            try out.flush();
            return true;
        };
        const pid = rest[0..sp];
        const key = std.mem.trim(u8, rest[sp + 1 ..], " \t");
        const spec = provider_mod.specFor(pid) orelse {
            try out.print("unknown provider '{s}' — see /model for the list\n", .{pid});
            try out.flush();
            return true;
        };
        if (key.len == 0) {
            try out.writeAll("usage: /key <provider> <key>\n");
            try out.flush();
            return true;
        }
        const live_key = arena.dupe(u8, key) catch key;
        const home = root.home;
        const saved = storeKey(root.io, root.gpa, arena, home, spec.id, key); // persist
        _ = keys.set(spec.id, live_key, if (saved) .stored else .session);
        if (std.mem.eql(u8, spec.id, "kimi")) _ = kimi_catalog.load(root.io, root.gpa, arena, live_key);
        try out.print("✓ {s} key set (live{s}) — now: /model {s}\n", .{ spec.id, if (saved) " + Keychain" else "", spec.id });
        try out.flush();
        return true;
    }
    if (std.mem.startsWith(u8, line, "/login")) {
        root.ensureStoredKeys(keys);
        // Interactive OAuth sign-in for the providers that have a device/PKCE
        // flow (codegraff, ChatGPT, kimi). Mirrors the `graff login`
        // subcommands but runs in-session and pulls the fresh key into the live
        // Keys, so this conversation keeps going without a restart. Pure
        // API-key providers don't log in — they point back at /key.
        const rest = std.mem.trim(u8, line["/login".len..], " \t");
        var lit = std.mem.tokenizeAny(u8, rest, " \t");
        var target = lit.next() orelse "";
        const login_targets = [_]PickItem{
            .{ .name = "codegraff", .desc = "free codegraff key (device-code OAuth)" },
            .{ .name = "chatgpt", .desc = "ChatGPT sign-in (also: codex, openai)" },
            .{ .name = "anthropic", .desc = "Claude subscription sign-in (also: ant)" },
            .{ .name = "console", .desc = "metered Console sign-in through the ant CLI" },
            .{ .name = "claude-agent", .desc = "your own Claude Code login, through `claude`" },
            .{ .name = "kimi", .desc = "Kimi Code sign-in (kimi.ai; /login kimi.com for China)" },
            .{ .name = "xai", .desc = "Grok / SuperGrok sign-in (device-code OAuth)" },
            .{ .name = "zai", .desc = "Z.AI Coding Plan sign-in (CLI OAuth)" },
        };
        // Bare /login: pick a provider on a TTY, else just list the options.
        if (target.len == 0) {
            if (main_mod.use_color and root.in != null) {
                const idx = listPicker(root, arena, out, "Log in to \xe2\x80\xba", &login_targets) orelse return true;
                target = login_targets[idx].name;
            } else {
                try out.writeAll("interactive logins (OAuth \xe2\x80\x94 no key to paste):\n");
                for (login_targets) |t| try out.print("  {s} /login {s:<10} {s}\n", .{ if (keys.get(@import("args.zig").loginTarget(t.name) orelse t.name) != null) "\xe2\x9c\x93" else "\xc2\xb7", t.name, t.desc });
                try out.print("{s}other providers use an API key:  /key <provider> <key>{s}\n", .{ style.dim, style.reset });
                try out.flush();
                return true;
            }
        }
        // Same names as `graff login`: every ChatGPT name, codex included, is
        // the plan's sign-in, chatgpt-new (ADR 0229).
        const console_login = std.ascii.eqlIgnoreCase(target, "console");
        const kimi_region = @import("oauth_kimi.zig").regionFromLoginName(target);
        target = @import("args.zig").loginTarget(target) orelse target;

        const home = root.home;
        try out.flush(); // hand stdout to the login flow's own writer
        if (std.mem.eql(u8, target, "codegraff")) {
            oauth.codegraffLogin(root.io, root.gpa, arena, home) catch |err| {
                try out.print("\xe2\x9c\x97 codegraff login failed: {t}\n", .{err});
                try out.flush();
                return true;
            };
        } else if (std.mem.eql(u8, target, "kimi")) {
            oauth.kimiLogin(root.io, root.gpa, arena, home, kimi_region) catch |err| {
                try out.print("\xe2\x9c\x97 kimi login failed: {t}\n", .{err});
                try out.flush();
                return true;
            };
        } else if (std.mem.eql(u8, target, "xai")) {
            oauth.xaiLogin(root.io, root.gpa, arena, home) catch |err| {
                try out.print("\xe2\x9c\x97 xai login failed: {t}\n", .{err});
                try out.flush();
                return true;
            };
        } else if (std.mem.eql(u8, target, "zai")) {
            oauth.zaiLogin(root.io, root.gpa, arena, home) catch |err| {
                try out.print("\xe2\x9c\x97 zai login failed: {t}\n", .{err});
                try out.flush();
                return true;
            };
        } else if (console_login) {
            const profile = @import("anthropic_profile.zig");
            profile.login(root.io, arena, profile.ProcessEnv{}, home) catch |err| {
                try out.print("\xe2\x9c\x97 Console login failed: {t}\n", .{err});
                try out.flush();
                return true;
            };
        } else if (std.mem.eql(u8, target, "anthropic")) {
            @import("oauth_anthropic.zig").login(root.io, root.gpa, arena, home, false) catch |err| {
                try out.print("\xe2\x9c\x97 anthropic login failed: {t}\n", .{err});
                try out.flush();
                return true;
            };
        } else if (std.mem.eql(u8, target, "claude-agent")) {
            const ca = @import("claude_agent_login.zig");
            ca.login(root.io, arena, @import("anthropic_profile.zig").ProcessEnv{}, home) catch |err| {
                try out.print("\xe2\x9c\x97 claude-agent login failed: {t}\n", .{err});
                try out.flush();
                return true;
            };
        } else if (std.mem.eql(u8, target, "chatgpt-new")) {
            @import("oauth_chatgpt.zig").login(root.io, root.gpa, arena, home) catch |err| {
                try out.print("\xe2\x9c\x97 chatgpt-new login failed: {t}\n", .{err});
                try out.flush();
                return true;
            };
        } else {
            // A pure API-key provider, or something unrecognized.
            if (provider_mod.specFor(target) != null) {
                try out.print("{s} uses an API key, not a login \xe2\x80\x94 /key {s} <key>\n", .{ target, target });
                try out.flush();
                return true;
            }
            try out.print("can't log into '{s}' \xe2\x80\x94 try /login codegraff | chatgpt | anthropic | console | claude-agent | kimi | xai | zai (others: /key <provider> <key>)\n", .{target});
            try out.flush();
            return true;
        }
        // Login wrote its credential file; pull the key into the live session.
        reloadLoginKey(root, keys, arena, if (console_login) "console" else target);
        try out.flush();
        return true;
    }
    if (std.mem.startsWith(u8, line, "/logout")) {
        const rest = std.mem.trim(u8, line["/logout".len..], " \t");
        const target = @import("args.zig").loginTarget(rest) orelse rest;
        const home = root.home;
        if (home.len == 0) {
            try out.writeAll("no HOME/USERPROFILE\n");
        } else if (std.mem.eql(u8, target, "chatgpt-new")) {
            const removed = try @import("oauth_chatgpt.zig").logoutSilent(root.io, root.gpa, arena, home);
            if (keys.source("chatgpt-new") == .login) keys.clear("chatgpt-new");
            if (std.mem.eql(u8, root.provider.id, "chatgpt-new") and root.provider.source == .login) root.provider.api_key = "";
            try out.writeAll(if (removed) "✓ signed out of ChatGPT on this computer\n" else "not signed in to ChatGPT\n");
        } else if (std.mem.eql(u8, target, "claude-agent")) {
            try @import("claude_agent_login.zig").logout(root.io, arena, home);
            if (keys.source("claude-agent") == .login) keys.clear("claude-agent");
        } else {
            try out.writeAll("usage: /logout chatgpt | claude-agent\n");
        }
        try out.flush();
        return true;
    }
    // startsWith, NOT eql: this branch owns BOTH `/images` (the URL opener,
    // dispatched on the exact match just below) and `/image <path>` (staging an
    // attachment). The #103 extraction overwrote this outer guard with a copy of
    // the inner exact-match, which made every `/image` line below unreachable -
    // the command stayed in the catalog and /help while answering "unknown".
    if (std.mem.startsWith(u8, line, "/image")) {
        if (std.mem.eql(u8, line, "/images")) return images_command.run(root, out);
        const path = std.mem.trim(u8, line["/image".len..], " \t");
        if (path.len == 0) {
            if (root.pending_image) |pi| {
                try out.print("staged image: {s} — send a message to include it ('/image clear' to drop)\n", .{pi.label});
            } else {
                try out.writeAll("usage: /image <path.png|jpg|gif|webp>  (attaches to your next message)\n");
            }
            try out.flush();
            return true;
        }
        if (std.mem.eql(u8, path, "clear")) {
            @import("vision_queue.zig").clear(root);
            try out.writeAll("cleared the staged image\n");
            try out.flush();
            return true;
        }
        var mbuf: [320]u8 = undefined; // the message, or (first 16 bytes) just the size
        const staged = stageImagePath(root, path);
        switch (staged) {
            .no_vision => try out.print("⚠ {s} can't see images — switch to a vision model first, e.g. /model claude-opus-4-8 or /model gpt-6-sol\n", .{root.provider.model}),
            .ok => |o| try out.print("📎 attached {s} ({s}) — sent with your next message\n", .{ path, vision.fmtBytes(mbuf[0..16], o.bytes) }),
            // Sized, distinct lines instead of "missing, or larger than 5MB" (#349).
            .too_large, .not_found, .read_error, .unsupported => try out.print("{s}\n", .{vision.stageMessage(&mbuf, staged, path)}),
        }
        try out.flush();
        return true;
    }
    if (try commands_paste.tryHandle(root, line, out)) return true;
    if (std.mem.eql(u8, line, "/strict")) {
        root.strict = !root.strict;
        @import("prompt_cache_hud.zig").noteBust(.mode);
        root.rebaseContextMeter();
        try out.print("strict mode {s} — {s}\n", .{
            if (root.strict) "ON" else "off",
            if (root.strict) "every message must be a tool; finish with attempt_completion" else "free-text replies allowed",
        });
        try out.flush();
        return true;
    }
    return false;
}

/// The one line `/compact` prints when it leaves history unchanged; null when
/// the compaction path already printed its own (empty/incomplete summary, a
/// first pinned-turn skip).
pub fn compactFailureText(err: anyerror, announced: bool) ?[]const u8 {
    return switch (err) {
        error.EmptySummary, error.IncompleteSummary => null,
        error.ActivePromptPinned => if (announced) null else "compaction skipped: the current turn must stay verbatim, history unchanged",
        error.ServerCompactionRequired => "compaction failed: history holds a provider compaction item and the provider did not compact it, history unchanged",
        error.InvalidCompactionResponse => "compaction failed: incomplete or invalid compacted history, history unchanged",
        error.Interrupted, error.Canceled => "compaction cancelled, history unchanged",
        error.ApiError => "compaction failed: provider error, history unchanged",
        error.CompactionOff => @import("gateway_compact.zig").credit_limit_off,
        else => "compaction failed, history unchanged",
    };
}

test "#1620 /compact names every failure instead of ending the session" {
    try std.testing.expect(compactFailureText(error.EmptySummary, false) == null);
    try std.testing.expect(compactFailureText(error.ActivePromptPinned, true) == null);
    for ([_]anyerror{ error.ActivePromptPinned, error.ServerCompactionRequired, error.InvalidCompactionResponse, error.ApiError, error.OutOfMemory }) |err|
        try std.testing.expect(std.mem.indexOf(u8, compactFailureText(err, false).?, "unchanged") != null);
}

test "#1620 a /compact that cannot run prints why and keeps the REPL going" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const support = @import("agent_compact_test_support.zig");
    var root = support.subAgent(a, false);
    root.compact_pin_degraded = false;
    // An opaque provider compaction item: a local summary must refuse it.
    root.messages = try support.msg1(a, "user", "earlier");
    try root.messages.append(try std.json.parseFromSliceLeaky(Value, a, "{\"type\":\"compaction\",\"encrypted_content\":\"x\"}", .{}));
    var keys: Keys = .{ .values = @splat("test") };
    var aw: Io.Writer.Allocating = .init(a);
    try std.testing.expect(try tryHandle(&root, &keys, a, "/compact", &aw.writer));
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "history unchanged") != null);
    try std.testing.expectEqual(@as(usize, 2), root.messages.items.len);
}

test {
    _ = @import("commands_edit.zig");
}
