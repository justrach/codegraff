const std = @import("std");
const Value = std.json.Value;

const providers = @import("providers.zig");
const Agent = @import("agent.zig").Agent;
const provider_mod = @import("provider.zig");
const Keys = provider_mod.Keys;
const Provider = provider_mod.Provider;

const applyProviderInner = providers.applyProviderInner;
const resolveProviderControlRequest = providers.resolveProviderControlRequest;
const modelQueryMayUseKimi = providers.modelQueryMayUseKimi;
const extractText = providers.extractText;

test "applyProviderInner preserves the server meter on an exact model re-selection" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p: Provider = .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-5", .context = 270_000 };
    var root: Agent = undefined;
    root.io = std.testing.io;
    root.jev_effort_pending = .{};
    root.provider = p;
    root.subagent_provider = null;
    root.subagent_provider_explicit = true; // this test is about the meter, not #371 re-derivation
    root.arena = a;
    root.registry = null;
    root.messages = std.json.Array.init(a);
    root.sub = false;
    root.strict = false;
    root.sys_normal = "";
    root.sys_strict = "";
    root.tools_anthropic = "";
    root.tools_openai = "";
    root.tools_responses = "";
    root.keep_context = true;
    root.last_context_tokens = 220_000;
    root.context_local_tokens = root.fullRequestEstimateTokens();
    root.last_cache_read = 12_345;
    root.cap_new = true;
    root.sox_json_object = true;
    root.effort_rejected = true;
    root.ws_off = true;
    root.ws_transport_failures = 2;
    _ = try applyProviderInner(&root, a, p, false);
    try std.testing.expect(root.tools_responses.len > 0);
    try std.testing.expectEqual(@as(usize, 0), root.tools_anthropic.len);
    try std.testing.expectEqual(@as(usize, 0), root.tools_openai.len);
    try std.testing.expectEqual(@as(u64, 220_000), root.last_context_tokens);
    try std.testing.expectEqual(@as(u64, 12_345), root.last_cache_read);
    try std.testing.expect(root.cap_new);
    try std.testing.expect(root.sox_json_object);
    try std.testing.expect(root.effort_rejected);
    try std.testing.expect(root.ws_off);

    var changed = p;
    changed.model = "gpt-5.1";
    _ = try applyProviderInner(&root, a, changed, false);
    try std.testing.expectEqual(root.fullRequestEstimateTokens(), root.last_context_tokens);
    try std.testing.expectEqual(root.last_context_tokens, root.context_local_tokens);
    try std.testing.expectEqual(@as(u64, 0), root.last_cache_read);
    try std.testing.expect(!root.cap_new);
    try std.testing.expect(!root.sox_json_object); // #543: relearned per provider
    try std.testing.expect(!root.effort_rejected);
    try std.testing.expect(!root.ws_off);
    try std.testing.expectEqual(@as(u8, 0), root.ws_transport_failures);
    var changed_format = changed;
    changed_format.id = "deepseek";
    changed_format.kind = .openai;
    changed_format.model = "deepseek-chat";
    _ = try applyProviderInner(&root, a, changed_format, false);
    try std.testing.expect(root.tools_openai.len > 0);
    try std.testing.expect(root.tools_responses.len > 0); // already paid for, remains cached
    try std.testing.expectEqual(@as(usize, 0), root.tools_anthropic.len);
}

test "set_model control resolves explicit provider/model fields" {
    var all = Keys{ .values = @splat("k") };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = try resolveProviderControlRequest(&all, arena, "chatgpt-new", "gpt-5.5", "");
    try std.testing.expectEqualStrings("chatgpt-new", plan.id);
    try std.testing.expectEqualStrings("gpt-5.5", plan.model);
    // The old provider id is an alias for the sign-in (ADR 0400).
    const old_id = try resolveProviderControlRequest(&all, arena, "codex", "gpt-5.5", "");
    try std.testing.expectEqualStrings("chatgpt-new", old_id.id);
    try std.testing.expectEqualStrings("gpt-5.5", old_id.model);

    const legacy = try resolveProviderControlRequest(&all, arena, "", "", "codegraff gpt-5.5");
    try std.testing.expectEqualStrings("codegraff", legacy.id);
    try std.testing.expectEqualStrings("gpt-5.5", legacy.model);
    try std.testing.expectError(error.InvalidModel, resolveProviderControlRequest(&all, arena, "", "definitely-not-a-model", ""));
    try std.testing.expectError(error.InvalidModel, resolveProviderControlRequest(&all, arena, "openai", "definitely-not-a-model", ""));

    const local = try resolveProviderControlRequest(&all, arena, "lmstudio", "user-loaded/model", "");
    try std.testing.expectEqualStrings("user-loaded/model", local.model);
}

test "Kimi catalog demand follows model request routing" {
    try std.testing.expect(modelQueryMayUseKimi(""));
    try std.testing.expect(!modelQueryMayUseKimi("codegraff"));
    try std.testing.expect(modelQueryMayUseKimi("kimi"));
    try std.testing.expect(modelQueryMayUseKimi("k3"));
}

test "extractText: string content, joined text blocks, and empties" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const plain = std.json.parseFromSliceLeaky(Value, a, "{\"content\":\"plain\"}", .{}) catch unreachable;
    try std.testing.expectEqualStrings("plain", extractText(a, plain));
    const blocks = std.json.parseFromSliceLeaky(Value, a, "{\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"text\",\"text\":\"b\"}]}", .{}) catch unreachable;
    try std.testing.expectEqualStrings("a\nb", extractText(a, blocks));
    const empty = std.json.parseFromSliceLeaky(Value, a, "{}", .{}) catch unreachable;
    try std.testing.expectEqualStrings("", extractText(a, empty));
    try std.testing.expectEqualStrings("", extractText(a, Value{ .null = {} }));
}

test "#2035 applyProviderInner keeps a below-estimate Responses count across same-wire seat switches" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const planner: Provider = .{ .id = "chatgpt-new", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-6.2-sol", .context = 500_000 };
    const executor: Provider = .{ .id = "chatgpt-new", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-6-luna", .context = 270_000 };

    var root: Agent = undefined;
    root.io = std.testing.io;
    root.jev_effort_pending = .{};
    root.provider = planner;
    root.subagent_provider = null;
    root.subagent_provider_explicit = true;
    root.arena = a;
    root.registry = null;
    root.messages = std.json.Array.init(a);
    root.sub = false;
    root.strict = false;
    root.review_mode = false;
    root.sys_override = null;
    root.ultracode_mode = false;
    root.reasoning = .ultra;
    root.sys_normal = "system";
    root.sys_strict = "";
    root.sys_ultra = "system";
    root.sys_ultra_strict = "";
    root.tools_anthropic = "";
    root.tools_openai = "";
    root.tools_responses = "[]";
    root.keep_context = true;
    root.last_context_tokens = 0;
    root.context_local_tokens = 0;
    root.last_usage_includes_output = false;
    root.last_cache_read = 0;
    root.cap_new = false;
    root.sox_json_object = false;
    root.effort_rejected = false;
    root.ws_off = false;
    root.ws_transport_failures = 0;
    root.compact_transport_failures = 0;
    root.fallback_active = false;
    root.fallback_blocked = false;
    try root.ensureRootTools(.responses);

    // Seed ~920 KB of retained encrypted reasoning so bytes/4 (~230k) crosses
    // gpt-6-luna's 216k compactAt while real server usage is only ~50k.
    const ciphertext = try a.alloc(u8, 920_000);
    @memset(ciphertext, 'R');
    var reasoning: std.json.ObjectMap = .empty;
    try reasoning.put(a, "type", .{ .string = "reasoning" });
    try reasoning.put(a, "encrypted_content", .{ .string = ciphertext });
    try root.messages.append(try @import("messages.zig").textMessage(a, "user", "delete the two directories"));
    try root.messages.append(.{ .object = reasoning });

    @import("agent_context.zig").replaceContextTokens(&root, 50_000);
    try std.testing.expectEqual(@as(u64, 50_000), root.effectiveContextTokens());
    try std.testing.expect(root.fullRequestEstimateTokens() > executor.compactAt());

    // Switching to the 270k executor seat must keep the calibrated count
    // instead of teleporting to raw ciphertext bytes/4 and triggering compact.
    _ = try applyProviderInner(&root, a, executor, false);
    try std.testing.expect(root.effectiveContextTokens() < 60_000);
    try std.testing.expect(!root.inputOverCompactThreshold());

    // Restoring back to the planner seat must also keep the calibrated count.
    _ = try applyProviderInner(&root, a, planner, false);
    try std.testing.expect(root.effectiveContextTokens() < 60_000);

    // Real growth after the seat switch still counts on top of the calibrated
    // meter and trips the executor's compaction threshold when genuinely full.
    _ = try applyProviderInner(&root, a, executor, false);
    const real_output = try a.alloc(u8, 720_000);
    @memset(real_output, 'x');
    try root.messages.append(try @import("messages.zig").textMessage(a, "user", real_output));
    try std.testing.expect(root.inputOverCompactThreshold());
}
