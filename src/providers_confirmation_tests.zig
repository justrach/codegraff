//! Offline /model confirmation regressions (#890). Imported by the test root.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const provider_mod = @import("provider.zig");
const Provider = provider_mod.Provider;
const Keys = provider_mod.Keys;
const providers = @import("providers.zig");
const pricing = @import("pricing.zig");
const serde = @import("serde.zig");

// Match the minimal applyProviderInner fixture in providers.zig. No catalog
// refresh or turn execution is involved; credentials are inert test strings.
fn agent(arena: std.mem.Allocator, home: []const u8, p: Provider) !Agent {
    var root: Agent = .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = std.testing.io,
        .client = undefined,
        .home = home,
        .provider = p,
        .subagent_provider_explicit = true,
        .messages = .init(arena),
        .sub = false,
        .label = "fixture",
        .out = null,
    };
    try root.messages.append(try @import("messages.zig").textMessage(arena, "user", "keep this conversation"));
    root.last_context_tokens = 220_000;
    root.context_local_tokens = 321;
    root.last_cache_read = 12_345;
    root.cap_new = true;
    root.sox_json_object = true;
    root.effort_rejected = true;
    root.ws_off = true;
    root.ws_transport_failures = 2;
    root.compact_transport_failures = 3;
    root.fallback_active = true;
    root.fallback_blocked = true;
    return root;
}

fn confirm(root: *Agent, arena: std.mem.Allocator, p: Provider, changed: bool) !void {
    const history = root.messages.items.ptr;
    const same_format = root.provider.kind == p.kind;
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try providers.switchProvider(root, arena, p, &output.writer);
    const text = output.writer.buffered();
    const prefix = try std.fmt.allocPrint(arena, "{s} {s} via {s} (", .{
        if (changed) "switched to" else "already using", p.model, p.id,
    });
    try std.testing.expect(std.mem.startsWith(u8, text, prefix));
    try std.testing.expect(std.mem.indexOf(u8, text, if (changed) "already using" else "switched to") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, if (same_format) "context kept" else "context translated & kept") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "saved for next session\n"));
    try std.testing.expectEqualStrings(p.id, root.provider.id);
    try std.testing.expectEqualStrings(p.model, root.provider.model);
    if (same_format) try std.testing.expect(history == root.messages.items.ptr);
    try std.testing.expectEqual(@as(usize, 1), root.messages.items.len);
    try std.testing.expectEqualStrings("keep this conversation", providers.extractText(arena, root.messages.items[0]));
    try std.testing.expect(!root.fallback_active);
    try std.testing.expect(!root.fallback_blocked);
    const saved = serde.loadModel(root.io, arena, root.home) orelse return error.ModelNotSaved;
    try std.testing.expectEqualStrings(p.id, saved.pid);
    try std.testing.expectEqualStrings(p.model, saved.model);
}

fn exercise(query: []const u8, target_provider: []const u8, target_model: []const u8, changed: bool) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    // Own the catalog for deterministic alias/routing tests, not live accounts.
    const previous = pricing.active_model_table;
    defer pricing.active_model_table = previous;
    const rows = [_]pricing.ModelInfo{
        .{ .provider = "openai", .name = "confirmation-model", .context = 270_000 },
        .{ .provider = "openai", .name = "confirmation-next", .context = 270_000 },
        .{ .provider = "codegraff", .name = "confirmation-model", .context = 270_000 },
    };
    pricing.active_model_table = &rows;
    var keys: Keys = .{ .values = @splat("offline-test-key") };
    const initial = try providers.resolveProviderControlRequest(&keys, arena, "openai", "confirmation-model", "");
    const selected = try providers.resolveProviderControlRequest(&keys, arena, target_provider, target_model, query);
    try std.testing.expectEqualStrings(if (target_provider.len == 0) "openai" else target_provider, selected.id);
    try std.testing.expectEqualStrings(if (target_model.len == 0) "confirmation-model" else target_model, selected.model);
    var root = try agent(arena, home, initial);
    // A stale saved preference proves no-op confirmation still applies/persists.
    serde.saveModel(root.io, home, "stale-provider", "stale-model");
    try confirm(&root, arena, selected, changed);
    if (!changed) {
        try std.testing.expectEqual(@as(u64, 220_000), root.last_context_tokens);
        try std.testing.expectEqual(@as(u64, 321), root.context_local_tokens);
        try std.testing.expectEqual(@as(u64, 12_345), root.last_cache_read);
        try std.testing.expect(root.cap_new and root.sox_json_object and root.effort_rejected and root.ws_off);
        try std.testing.expectEqual(@as(u8, 2), root.ws_transport_failures);
        try std.testing.expectEqual(@as(u8, 3), root.compact_transport_failures);
    } else {
        try std.testing.expectEqual(root.fullRequestEstimateTokens(), root.last_context_tokens);
        try std.testing.expectEqual(root.last_context_tokens, root.context_local_tokens);
        try std.testing.expectEqual(@as(u64, 0), root.last_cache_read);
        try std.testing.expect(!root.cap_new and !root.sox_json_object and !root.effort_rejected and !root.ws_off);
        try std.testing.expectEqual(@as(u8, 0), root.ws_transport_failures);
        try std.testing.expectEqual(@as(u8, 0), root.compact_transport_failures);
    }
    // Repeating even a genuine switch must now announce the current selection.
    try confirm(&root, arena, selected, false);
}

test "#890 confirmation: repeated resolved selection preserves server state and persists" {
    try exercise("", "openai", "confirmation-model", false);
}

test "#890 confirmation: normalized alias resolves to the active selection" {
    try exercise("CONFIRMATION_MODEL", "", "", false);
}

test "#890 confirmation: different provider with the same model is a switch" {
    try exercise("", "codegraff", "confirmation-model", true);
}

test "#890 confirmation: different model on the same provider is a switch" {
    try exercise("", "openai", "confirmation-next", true);
}

test "#890 confirmation: same identity refreshes context endpoint and wire format" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const initial: Provider = .{
        .id = "openai",
        .model = "confirmation-model",
        .kind = .openai,
        .auth = .bearer,
        .url = "https://initial.invalid/v1/chat/completions",
        .api_key = "offline-test-key",
        .context = 270_000,
    };
    var root = try agent(arena, home, initial);
    serde.saveModel(root.io, home, "stale-provider", "stale-model");
    var refreshed = initial;
    refreshed.context = 400_000;
    refreshed.url = "https://refreshed.invalid/v1/messages";
    refreshed.kind = .anthropic;
    try confirm(&root, arena, refreshed, false);
    try std.testing.expectEqual(refreshed.context, root.provider.context);
    try std.testing.expectEqualStrings(refreshed.url, root.provider.url);
    try std.testing.expectEqual(refreshed.kind, root.provider.kind);
    // Explicitly choosing the active fallback still persists that identity.
    root.fallback_active = true;
    root.fallback_blocked = true;
    serde.saveModel(root.io, home, "stale-provider", "stale-model");
    try confirm(&root, arena, refreshed, false);
}

const credit = @import("credit_fallback.zig");
const mailbox = @import("acp_ask.zig");

test "credit fallback: require consent only for an exhausted credit seat rotating to a meter" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var keys: Keys = .{ .values = @splat(null) };
    _ = keys.set("codegraff", "credits", .login);
    _ = keys.set("anthropic", "api-key", .profile);
    var root = try agent(arena, "", try keys.providerById("codegraff", "initial"));
    const tried = &[_][]const u8{root.provider.id};
    try std.testing.expect(providers.nextFallbackProvider(keys, root.provider.id, tried, &.{}) == null);
    const next = providers.nextFallbackProvider(keys, root.provider.id, tried, &.{"anthropic"}).?;
    const quota = "provider quota/billing cap: credit or allowance exhausted";
    try std.testing.expect(providers.failoverEligible(root.provider.id, quota));
    try std.testing.expect(!credit.allow(&root, next, error.ProviderQuotaExceeded, quota));
    try std.testing.expect(std.mem.startsWith(u8, root.last_api_error.?, quota));
    try std.testing.expect(std.mem.indexOf(u8, root.last_api_error.?, "/model") != null);
    root.provider.source = .environment;
    try std.testing.expect(!credit.allow(&root, next, error.ApiError, "INSUFFICIENT_QUOTA"));
    try std.testing.expect(credit.allow(&root, next, error.ApiError, "model_not_found"));
    try std.testing.expect(credit.allow(&root, next, error.ProviderAuthenticationFailed, "unauthorized"));
    try std.testing.expect(credit.allow(&root, next, error.ProviderAccessDenied, "403"));
    _ = keys.set("anthropic", "plan", .login);
    const plan = providers.nextFallbackProvider(keys, root.provider.id, tried, &.{"anthropic"}).?;
    try std.testing.expect(credit.allow(&root, plan, error.ProviderQuotaExceeded, quota));
    _ = keys.set("mlx", "local", .stored);
    try std.testing.expect(credit.allow(&root, try keys.providerById("mlx", "local-model"), error.ProviderQuotaExceeded, quota));
    root.provider = plan;
    try std.testing.expect(credit.allow(&root, next, error.ProviderQuotaExceeded, quota));
}

test "credit fallback: ACP requires this prompt's paid choice and never consumes automation input" {
    const main = @import("main.zig");
    const elicit = @import("acp_elicit.zig");
    const ask = @import("ask_user.zig");
    const answers = @import("ask_user_answers.zig");
    const saved_json = main.json_mode;
    const saved_mode = elicit.mode;
    const saved_human = ask.g_no_human;
    const cancelled = Agent.esc_cancel.swap(false, .acq_rel);
    const acp_cancel = &@import("acp_engine.zig").cancel_flag;
    const saved_cancel = acp_cancel.swap(false, .acq_rel);
    defer {
        main.json_mode = saved_json;
        elicit.mode = saved_mode;
        ask.g_no_human = saved_human;
        Agent.esc_cancel.store(cancelled, .release);
        acp_cancel.store(saved_cancel, .release);
    }
    main.json_mode = true;
    ask.g_no_human = false;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var keys: Keys = .{ .values = @splat("secret-key") };
    _ = keys.set("openai", "secret-key", .environment);
    var root = try agent(arena, "", try keys.providerById("codegraff", "initial"));
    const next = try keys.providerById("openai", "fallback-model");
    var input: std.Io.Reader = .fixed("yes\n");
    var inbox: @import("acp_inbox.zig").Inbox = .{ .gpa = root.gpa, .io = root.io, .reader = &input };
    var wire: std.Io.Writer.Allocating = .init(arena);
    root.out = &wire.writer;
    root.steer_inbox = &inbox;
    root.in = &input;
    const detail = "credits exhausted; switch with /model";
    root.last_api_error = detail;
    elicit.mode = .legacy;
    try std.testing.expect(!credit.allow(&root, next, error.ApiError, detail));
    try std.testing.expectEqualStrings("yes\n", input.buffered());
    root.in = null;
    elicit.mode = .none;
    try std.testing.expect(!credit.allow(&root, next, error.ApiError, detail));
    elicit.mode = .legacy;
    ask.g_no_human = true;
    try std.testing.expect(!credit.allow(&root, next, error.ApiError, detail));
    ask.g_no_human = false;
    Agent.esc_cancel.store(true, .release);
    try std.testing.expect(!credit.allow(&root, next, error.ApiError, detail));
    Agent.esc_cancel.store(false, .release);
    try std.testing.expectEqual(0, wire.written().len);

    mailbox.attach(root.io, root.gpa);
    defer mailbox.detach();
    const before = answers.answeredCount();
    try std.testing.expect(mailbox.reply("yes", false));
    try std.testing.expect(!credit.allow(&root, next, error.ApiError, detail));
    const event = try std.json.parseFromSliceLeaky(std.json.Value, arena, wire.written(), .{});
    const question = event.object.get("question").?.string;
    for ([_][]const u8{ "Codegraff credits", "fallback-model", "openai", "session", "billed" }) |term|
        try std.testing.expect(std.mem.indexOf(u8, question, term) != null);
    try std.testing.expect(std.mem.indexOf(u8, wire.written(), "secret-key") == null);
    const choices = event.object.get("input").?.object.get("options").?.array.items;
    try std.testing.expectEqualStrings("Stay on Codegraff", choices[0].string);
    const stale = try arena.dupe(u8, choices[1].string);
    try std.testing.expect(mailbox.reply(stale, false));
    try std.testing.expect(!credit.allow(&root, next, error.ApiError, detail));
    try std.testing.expect(mailbox.replyWithout(.dismissed));
    try std.testing.expect(!credit.allow(&root, next, error.ApiError, detail));
    try std.testing.expectEqualStrings(detail, root.last_api_error.?);
    try std.testing.expectEqualStrings("codegraff", root.provider.id);
    try std.testing.expectEqual(1, root.messages.items.len);

    // An immediate client response after the event flush, before wait().
    const Client = struct {
        fn drain(w: *std.Io.Writer, _: []const []const u8, _: usize) std.Io.Writer.Error!usize {
            const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{}) catch return error.WriteFailed;
            defer parsed.deinit();
            const opts = parsed.value.object.get("input").?.object.get("options").?.array.items;
            if (!mailbox.reply(opts[1].string, false)) return error.WriteFailed;
            w.end = 0;
            return 0;
        }
    };
    var buf: [2048]u8 = undefined;
    var client: std.Io.Writer = .{ .buffer = &buf, .vtable = &.{ .drain = Client.drain } };
    root.out = &client;
    try std.testing.expect(credit.allow(&root, next, error.ProviderQuotaExceeded, detail));
    try std.testing.expectEqual(before, answers.answeredCount());
}
