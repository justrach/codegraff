const std = @import("std");
const provider_mod = @import("provider.zig");
const pricing = @import("pricing.zig");
const catalog = @import("router_catalog.zig");
const native = @import("provider_nanoattention.zig");
const Agent = @import("agent.zig").Agent;

test "native Flint routes locally, honors its configured context, and never falls back" {
    const old_context = provider_mod.g_context_override;
    defer provider_mod.g_context_override = old_context;
    const saved_table = pricing.active_model_table;
    defer pricing.active_model_table = saved_table;

    const spec = provider_mod.specFor("nanoattention").?;
    try std.testing.expectEqualStrings("flint", spec.default_model);
    try std.testing.expectEqualStrings("NANOATTENTION_API_KEY", spec.env_key);
    try std.testing.expect(spec.takes_effort);
    try std.testing.expectEqualStrings("nanoattention", (try (provider_mod.Keys{ .values = @splat("local") }).providerById("nanoattention", "flint")).id);
    try std.testing.expectEqual(@as(u64, 32_768), (try (provider_mod.Keys{ .values = @splat("local") }).providerById("nanoattention", "flint")).context);

    provider_mod.g_context_override = 4096;
    try std.testing.expectEqual(@as(u64, 4096), (try (provider_mod.Keys{ .values = @splat("local") }).providerById("nanoattention", "flint")).context);
    provider_mod.g_context_override = 65_536;
    try std.testing.expectEqual(@as(u64, 65_536), (try (provider_mod.Keys{ .values = @splat("local") }).providerById("nanoattention", "flint")).context);
    const no_keys: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expectError(error.MissingKey, no_keys.providerById("nanoattention", "flint"));
    try std.testing.expectError(error.MissingKey, no_keys.providerFor("flint"));
}

test "native Flint chat and catalog routes share a validated loopback override" {
    const old = native.url_override;
    defer native.url_override = old;
    native.url_override = "http://localhost:43123/v1/chat/completions";

    const spec = provider_mod.specFor("nanoattention").?;
    const keys = provider_mod.Keys{ .values = @splat("local") };
    const route = try keys.providerById("nanoattention", "flint");
    try std.testing.expectEqualStrings("http://localhost:43123/v1/chat/completions", route.url);
    try std.testing.expectEqualStrings("http://localhost:43123/v1/models", catalog.modelsUrl(spec));
    try std.testing.expect(!native.validEndpoint("http://example.com:43123/v1/chat/completions"));
}

fn expectNanoattentionEffortPayloads(model: []const u8, model_field: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const messages = std.json.Array.init(arena);
    var agent: Agent = .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{
            .id = "nanoattention",
            .kind = .openai,
            .auth = .bearer,
            .url = native.default_chat_url,
            .api_key = "local",
            .model = model,
            .context = 32_768,
        },
        .messages = messages,
        .sub = false,
        .label = "",
        .out = null,
        .sys_normal = "system",
    };
    const default_body = try agent.buildBody(null, false, false, false);
    defer std.testing.allocator.free(default_body);
    try std.testing.expect(std.mem.indexOf(u8, default_body, model_field) != null);
    try std.testing.expect(std.mem.indexOf(u8, default_body, "\"reasoning_effort\":\"low\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, default_body, "\"temperature\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, default_body, "\"top_p\"") == null);

    agent.reasoning = .none;
    const off_body = try agent.buildBody(null, false, false, false);
    defer std.testing.allocator.free(off_body);
    try std.testing.expect(std.mem.indexOf(u8, off_body, "\"reasoning_effort\":\"off\"") != null);

    agent.reasoning = .high;
    const high_body = try agent.buildBody(null, false, false, false);
    defer std.testing.allocator.free(high_body);
    try std.testing.expect(std.mem.indexOf(u8, high_body, "\"reasoning_effort\":\"high\"") != null);

    agent.compaction_request = true;
    const compact_body = try agent.buildBody(null, false, false, false);
    defer std.testing.allocator.free(compact_body);
    try std.testing.expect(std.mem.indexOf(u8, compact_body, "\"reasoning_effort\":\"off\"") != null);
    agent.compaction_request = false;

    agent.reasoning = .max;
    const max_body = try agent.buildBody(null, false, false, false);
    defer std.testing.allocator.free(max_body);
    try std.testing.expect(std.mem.indexOf(u8, max_body, "\"reasoning_effort\":\"xhigh\"") != null);

    agent.effort_rejected = true;
    const fallback_body = try agent.buildBody(null, false, false, false);
    defer std.testing.allocator.free(fallback_body);
    try std.testing.expect(std.mem.indexOf(u8, fallback_body, "\"reasoning_effort\"") == null);
}

test "native Flint request sends mapped reasoning_effort and omits sampling controls" {
    try expectNanoattentionEffortPayloads("flint", "\"model\":\"flint\"");
}

test "native Qwen4-35B-A3B routes locally, honors configured context, and sends effort controls" {
    const old_context = provider_mod.g_context_override;
    defer provider_mod.g_context_override = old_context;
    const saved_table = pricing.active_model_table;
    defer pricing.active_model_table = saved_table;

    const keys = provider_mod.Keys{ .values = @splat("local") };
    const by_id = try keys.providerById("nanoattention", "qwen4-35b-a3b");
    try std.testing.expectEqualStrings("nanoattention", by_id.id);
    try std.testing.expectEqualStrings("qwen4-35b-a3b", by_id.model);
    try std.testing.expectEqual(@as(u64, 32_768), by_id.context);

    const inferred = try keys.providerFor("qwen4-35b-a3b");
    try std.testing.expectEqualStrings("nanoattention", inferred.id);
    try std.testing.expectEqualStrings("qwen4-35b-a3b", inferred.model);
    try std.testing.expectEqual(@as(u64, 32_768), inferred.context);

    provider_mod.g_context_override = 65_536;
    try std.testing.expectEqual(@as(u64, 65_536), (try keys.providerFor("qwen4-35b-a3b")).context);
    provider_mod.g_context_override = 131_072;
    try std.testing.expectEqual(@as(u64, 131_072), (try keys.providerById("nanoattention", "qwen4-35b-a3b")).context);

    const no_keys: provider_mod.Keys = .{ .values = @splat(null) };
    try std.testing.expectError(error.MissingKey, no_keys.providerById("nanoattention", "qwen4-35b-a3b"));
    try std.testing.expectError(error.MissingKey, no_keys.providerFor("qwen4-35b-a3b"));

    try expectNanoattentionEffortPayloads("qwen4-35b-a3b", "\"model\":\"qwen4-35b-a3b\"");
}
