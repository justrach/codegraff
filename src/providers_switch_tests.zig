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
    root.parallel_rejected = true;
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
    try std.testing.expect(root.parallel_rejected);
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
    try std.testing.expect(!root.parallel_rejected);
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

const messages = @import("messages.zig");
const wake = @import("session_wake.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

fn route(kind: Provider.Kind) Provider {
    const id: []const u8 = switch (kind) {
        .openai => "deepseek",
        .responses => "openai",
        .anthropic => "anthropic",
        .interactions => "google",
    };
    const keys: Keys = .{ .values = @splat(null) };
    const spec = provider_mod.specFor(id).?;
    var p = keys.build(spec, "PRIVATE_KEY", spec.default_model);
    p.account = "PRIVATE_ACCOUNT";
    return p;
}

fn switchRoot(a: std.mem.Allocator, kind: Provider.Kind, json: []const u8) !Agent {
    return .{
        .gpa = a,
        .arena = a,
        .io = std.testing.io,
        .client = undefined,
        .provider = route(kind),
        .subagent_provider = route(.openai),
        .subagent_provider_explicit = true,
        .messages = (try std.json.parseFromSliceLeaky(Value, a, json, .{})).array,
        .sub = false,
        .label = "fixture",
        .out = null,
    };
}

fn switched(root: *Agent, kind: Provider.Kind) ![]const u8 {
    _ = try applyProviderInner(root, root.arena, route(kind), false);
    try equal(kind, root.provider.kind);
    try equal(Provider.Kind.openai, root.subagent_provider.?.kind);
    try equal(root.last_context_tokens, root.fullRequestEstimateTokens());
    const gaps = @import("history_wire.zig").prepareWithGaps(root.arena, kind, &root.messages);
    try equal(0, gaps.reads);
    try equal(0, gaps.effects);
    const json = try std.json.Stringify.valueAlloc(root.arena, root.messages.items, .{});
    for ([_][]const u8{ "PRIVATE_", "\"tool_calls\"", "\"tool_use\"", "\"tool_result\"", "\"function_call\"", "\"function_result\"", "\"function_call_output\"" }) |bad|
        try expect(std.mem.indexOf(u8, json, bad) == null);
    return json;
}

test "provider handoff: edit and bounced completion survive multiple wire changes, never as calls or proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try switchRoot(a, .responses,
        \\[{"role":"user","content":"fix parser"},
        \\ {"role":"assistant","content":"PRIVATE_preamble"},
        \\ {"type":"reasoning","encrypted_content":"PRIVATE_thought"},
        \\ {"type":"function_call","call_id":"PRIVATE_edit","name":"edit_file","arguments":"PRIVATE_args"},
        \\ {"type":"function_call_output","call_id":"PRIVATE_edit","output":"replaced 1 occurrence in src/parser.zig"},
        \\ {"type":"function_call","call_id":"PRIVATE_finish","name":"attempt_completion","arguments":"{\"result\":\"PRIVATE_unsupported_claim\"}"},
        \\ {"type":"function_call_output","call_id":"PRIVATE_finish","output":"[error] completion blocked: verification missing"}]
    );
    root.eval_cmd = "PRIVATE_verifier";
    root.eval_repair_pending = true;
    try root.todos.append(a, .{ .content = "verify parser (PRIVATE_description)", .status = "pending" });
    try root.todos.append(a, .{ .content = "verify parked work", .status = "pending", .retired = true });
    root.health.snapshot = .{ .batches = 2, .edits = 1, .failures = 1, .open_items = 99, .verdict = .passed, .freshness = .stale };
    root.health.errors[0] = 1234567890;
    for ([_]Provider.Kind{ .interactions, .openai, .anthropic, .responses }) |kind| {
        const json = try switched(&root, kind);
        try std.testing.expectEqualStrings("fix parser", messages.latestUserText(root.messages.items));
        try equal(3, root.messages.items.len);
        for (root.messages.items[1..]) |item| try expect(wake.isNotice(item));
        try expect(std.mem.indexOf(u8, json, "edit_file: replaced 1 occurrence in src/parser.zig") != null);
        try expect(std.mem.indexOf(u8, json, "attempt_completion [error]: completion blocked") != null);
        try expect(std.mem.indexOf(u8, json, "Open verification items: 1") != null);
        try expect(std.mem.indexOf(u8, json, "Recorded edits: 1; failures: 1") != null);
        try expect(std.mem.indexOf(u8, json, "eval needs repair") != null);
        try expect(std.mem.indexOf(u8, json, "passed") == null and std.mem.indexOf(u8, json, "1234567890") == null);
        try expect(root.eval_repair_pending and !root.eval_verified and root.completed == null);
        try equal(2, root.health.snapshot.batches);
        try equal(0, root.history_rewrites);
        try equal(1, root.history_edits);
        const body = try root.buildBody(null, false, false, false);
        try expect(std.mem.indexOf(u8, body, "attempt_completion [error]: completion blocked") != null);
        try expect(std.mem.indexOf(u8, body, wake.origin_key) == null);
        try expect(std.mem.indexOf(u8, body, "PRIVATE_unsupported_claim") == null);
    }
}

test "provider handoff: Messages parallel errors and sensitive results remain ordered before the next human turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var root = try switchRoot(arena.allocator(), .anthropic,
        \\[{"role":"user","content":"change it"},
        \\ {"role":"assistant","content":[{"type":"thinking","thinking":"PRIVATE_plan"},{"type":"tool_use","id":"a","name":"shell","input":{}},{"type":"tool_use","id":"b","name":"edit_file","input":{}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"b","is_error":true,"content":[{"type":"text","text":"miss in"},{"type":"image","data":"PRIVATE_image"},{"type":"thought","text":"PRIVATE_thought"},{"type":"text","text":"file.zig"}]},{"type":"tool_result","tool_use_id":"a","content":"account PRIVATE_ACCOUNT"}]},
        \\ {"role":"user","content":"new direction"}]
    );
    _ = try switched(&root, .responses);
    const items = root.messages.items;
    try equal(4, items.len);
    try expect(std.mem.indexOf(u8, extractText(root.arena, items[1]), "edit_file [error]: miss in file.zig") != null);
    try expect(std.mem.indexOf(u8, extractText(root.arena, items[2]), "shell: [sensitive result withheld]") != null);
    try expect(messages.trailingUserIs(items, "new direction"));
}

test "provider handoff: Interactions preserves typed human prompt, failed check and final, not opaque steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var root = try switchRoot(arena.allocator(), .interactions,
        \\[{"type":"user_input","content":[{"type":"text","text":"check parser"}]},
        \\ {"type":"model_output","content":[{"type":"text","text":"PRIVATE_preamble"}]},
        \\ {"type":"thought","signature":"PRIVATE_signature"},
        \\ {"type":"function_call","id":"c","name":"eval","arguments":{"command":"PRIVATE_cmd"}},
        \\ {"type":"function_result","call_id":"c","name":"eval","result":[{"type":"text","text":"[error] assertion 42"}]},
        \\ {"type":"model_output","content":[{"type":"thought","text":"PRIVATE_inner"},{"type":"text","text":"Not fixed yet."}]}]
    );
    const json = try switched(&root, .openai);
    try std.testing.expectEqualStrings("check parser", messages.latestUserText(root.messages.items));
    try expect(std.mem.indexOf(u8, json, "eval [error]: assertion 42") != null);
    try std.testing.expectEqualStrings("Not fixed yet.", extractText(root.arena, root.messages.items[2]));
}

test "provider handoff: Chat receipts are bounded, keep errors through read bursts and respect keep-context off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try switchRoot(a, .openai,
        \\[{"role":"user","content":"fix it"},
        \\ {"role":"assistant","reasoning_content":"PRIVATE_reason","tool_calls":[{"id":"a","function":{"name":"shell","arguments":"PRIVATE_argv"}}]},
        \\ {"role":"tool","tool_call_id":"a","content":"[error] fixture failed"}]
    );
    for (0..20) |i| {
        const id = try std.fmt.allocPrint(a, "read-{d}", .{i});
        const body = try std.fmt.allocPrint(a, "line {d} {s}", .{ i, &@import("util.zig").repeatBytes("é", 2000) });
        try root.messages.append(try messages.toolResultMessage(a, .openai, id, body, false));
    }
    var clear = root;
    clear.keep_context = false;
    _ = try switched(&clear, .anthropic);
    try equal(0, clear.messages.items.len);
    const json = try switched(&root, .anthropic);
    try expect(std.mem.indexOf(u8, json, "shell [error]: fixture failed") != null);
    try expect(std.mem.indexOf(u8, json, "line 19") != null);
    try expect(json.len < 5000 and std.unicode.utf8ValidateSlice(json));
    try std.testing.expectEqualStrings("fix it", messages.latestUserText(root.messages.items));
}
