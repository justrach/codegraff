//! Workspace-local OpenAI-compatible router configuration.
//!
//! `.graff/.config.router` or the file selected by GRAFF_ROUTER_CONFIG contains
//! endpoint metadata only. Credentials stay in the named environment variable
//! or Graff's existing secure key store.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const provider = @import("provider.zig");
const pricing = @import("pricing.zig");

pub const path = ".graff/.config.router";

pub const Error = error{
    InvalidJson,
    ExpectedObject,
    MissingId,
    MissingBaseUrl,
    MissingEnvKey,
    MissingDefaultModel,
    InvalidId,
    DuplicateId,
    InvalidBaseUrl,
    InvalidEnvKey,
    InvalidDefaultModel,
    InvalidEffortMode,
    InvalidTokenLimit,
    InvalidReasoningLimit,
    OutputExceedsContext,
    InvalidName,
    InlineSecret,
};

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn tokenLimit(object: std.json.ObjectMap, name: []const u8) Error!?u32 {
    const value = object.get(name) orelse return null;
    if (value != .integer or value.integer <= 0) return error.InvalidTokenLimit;
    return std.math.cast(u32, value.integer) orelse error.InvalidTokenLimit;
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 48 or !std.ascii.isAlphanumeric(id[0])) return false;
    for (id) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    return true;
}

fn validEnvKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 128 or !(std.ascii.isAlphabetic(key[0]) or key[0] == '_')) return false;
    for (key) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

fn validModel(model: []const u8) bool {
    if (model.len == 0 or model.len > 256) return false;
    for (model) |c| if (std.ascii.isWhitespace(c) or c < 0x20 or c == 0x7f) return false;
    return true;
}

fn validBaseUrl(url: []const u8) bool {
    if (url.len == 0 or url.len > 2048) return false;
    const scheme_len: usize = if (std.mem.startsWith(u8, url, "https://"))
        "https://".len
    else if (std.mem.startsWith(u8, url, "http://"))
        "http://".len
    else
        return false;
    if (url.len <= scheme_len or url[scheme_len] == '/' or std.mem.indexOfAny(u8, url, "?#") != null) return false;
    for (url) |c| if (std.ascii.isWhitespace(c) or c < 0x20 or c == 0x7f) return false;
    return true;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

pub fn parse(arena: Allocator, data: []const u8) (Error || Allocator.Error)!provider.ProviderSpec {
    const value = std.json.parseFromSliceLeaky(Value, arena, data, .{ .allocate = .alloc_always }) catch
        return error.InvalidJson;
    if (value != .object) return error.ExpectedObject;
    if (value.object.get("api_key") != null or value.object.get("key") != null or value.object.get("token") != null)
        return error.InlineSecret;
    const id = stringField(value.object, "id") orelse return error.MissingId;
    const base_value = stringField(value.object, "base_url") orelse return error.MissingBaseUrl;
    const env_key = stringField(value.object, "env_key") orelse return error.MissingEnvKey;
    const default_model = stringField(value.object, "default_model") orelse return error.MissingDefaultModel;
    if (!validId(id)) return error.InvalidId;
    for (provider.provider_specs) |spec|
        if (std.mem.eql(u8, spec.id, id)) return error.DuplicateId;
    if (!validBaseUrl(base_value)) return error.InvalidBaseUrl;
    if (!validEnvKey(env_key)) return error.InvalidEnvKey;
    if (!validModel(default_model)) return error.InvalidDefaultModel;
    const context = try tokenLimit(value.object, "context_window");
    const output = try tokenLimit(value.object, "max_output_tokens");
    const raw_limit = tokenLimit(value.object, "raw_reasoning_limit_bytes") catch return error.InvalidReasoningLimit;
    if (raw_limit) |limit| if (limit > 512 * 1024) return error.InvalidReasoningLimit;
    if (context != null and output != null and output.? > context.?) return error.OutputExceedsContext;

    const base_url = std.mem.trimEnd(u8, base_value, "/");
    const display_name = stringField(value.object, "name") orelse id;
    if (!validName(display_name)) return error.InvalidName;
    const takes_effort = if (value.object.get("takes_effort")) |field|
        field == .bool and field.bool
    else
        false;
    const effort_only = if (value.object.get("reasoning_effort_only")) |field| switch (field) {
        .bool => field.bool,
        else => return error.InvalidEffortMode,
    } else false;
    return .{
        .id = try arena.dupe(u8, id),
        .display_name = try arena.dupe(u8, display_name),
        .kind = .openai,
        .auth = .bearer,
        .url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{base_url}),
        .env_key = try arena.dupe(u8, env_key),
        .default_model = try arena.dupe(u8, default_model),
        .default_limits = .{ .context_window = context, .max_output_tokens = output, .raw_reasoning_limit_bytes = raw_limit },
        .catalog = .openai,
        .models_url = try std.fmt.allocPrint(arena, "{s}/models", .{base_url}),
        .takes_effort = takes_effort or effort_only,
        .reasoning_effort_only = effort_only,
    };
}

/// The router's strings, copied out of the session arena. A catalog fetch for
/// it runs on a detached worker (ADR 0340) that can still be reading its id
/// and URL after `main` frees that arena on the way out; these few bytes are
/// never freed, so the worker reads valid memory until the process ends.
fn outliveSession(spec: provider.ProviderSpec) Allocator.Error!provider.ProviderSpec {
    const process = std.heap.smp_allocator;
    var out = spec;
    inline for (.{ "id", "display_name", "url", "env_key", "default_model", "models_url" }) |field|
        @field(out, field) = try process.dupe(u8, @field(spec, field));
    return out;
}

/// Explicit configuration must be independent of the task's working directory.
/// Never fall back to a workspace-selected endpoint if an override fails.
pub fn load(io: Io, arena: Allocator, override: ?[]const u8) !void {
    if (override) |file| if (!std.fs.path.isAbsolute(file)) return error.AbsolutePathRequired;
    const data = Io.Dir.cwd().readFileAlloc(io, override orelse path, arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            if (override != null) return err;
            provider.additional_router = null;
            return;
        },
        else => return err,
    };
    const spec = try outliveSession(try parse(arena, data));
    provider.additional_router = spec;
    const fallback = [_]pricing.ModelInfo{defaultRow(spec)};
    if (!pricing.activateProviderModels(arena, spec.id, &fallback)) return error.OutOfMemory;
}

fn defaultRow(spec: provider.ProviderSpec) pricing.ModelInfo {
    return .{
        .provider = spec.id,
        .name = spec.default_model,
        .context = spec.default_limits.context_window orelse pricing.default_context,
        .supports_reasoning = spec.takes_effort,
    };
}

/// Retain the explicit model and window through catalog replacement. Pickers
/// and ACP read the active table independently of the selected Provider.
pub fn activatePinned(arena: Allocator, spec: provider.ProviderSpec, discovered: []const pricing.ModelInfo) bool {
    const rows = arena.alloc(pricing.ModelInfo, discovered.len + 1) catch return false;
    @memcpy(rows[0..discovered.len], discovered);
    for (rows[0..discovered.len]) |*row| {
        if (!std.mem.eql(u8, row.name, spec.default_model)) continue;
        if (spec.default_limits.context_window) |window| row.context = window;
        return pricing.activateProviderModels(arena, spec.id, rows[0..discovered.len]);
    }
    rows[discovered.len] = defaultRow(spec);
    return pricing.activateProviderModels(arena, spec.id, rows);
}

test "parse derives OpenAI-compatible endpoints without accepting a secret" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const spec = try parse(state.allocator(),
        \\{
        \\  "id": "myrouter",
        \\  "name": "My Router",
        \\  "base_url": "https://router.example.com/v1/",
        \\  "env_key": "MYROUTER_API_KEY",
        \\  "default_model": "example/model",
        \\  "takes_effort": true
        \\}
    );
    try std.testing.expectEqualStrings("myrouter", spec.id);
    try std.testing.expectEqualStrings("https://router.example.com/v1/chat/completions", spec.url);
    try std.testing.expectEqualStrings("https://router.example.com/v1/models", spec.models_url);
    try std.testing.expect(spec.takes_effort);
}

test "parse rejects collisions and malformed router fields" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const allocator = state.allocator();
    try std.testing.expectError(error.DuplicateId, parse(allocator,
        \\{"id":"openai","base_url":"https://example.com/v1","env_key":"KEY","default_model":"m"}
    ));
    try std.testing.expectError(error.InvalidBaseUrl, parse(allocator,
        \\{"id":"custom","base_url":"file:///tmp","env_key":"KEY","default_model":"m"}
    ));
    try std.testing.expectError(error.InvalidEnvKey, parse(allocator,
        \\{"id":"custom","base_url":"https://example.com/v1","env_key":"BAD-KEY","default_model":"m"}
    ));
    try std.testing.expectError(error.InlineSecret, parse(allocator,
        \\{"id":"custom","base_url":"https://example.com/v1","env_key":"KEY","default_model":"m","api_key":"secret"}
    ));
}

test "the router's strings outlive the session arena a detached catalog worker may outlast" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    const spec = try outliveSession(try parse(state.allocator(),
        \\{"id": "myrouter", "base_url": "https://router.example.com/v1", "env_key": "MYROUTER_API_KEY", "default_model": "m"}
    ));
    state.deinit(); // the testing allocator poisons what it frees
    try std.testing.expectEqualStrings("myrouter", spec.id);
    try std.testing.expectEqualStrings("https://router.example.com/v1/models", spec.models_url);
    try std.testing.expectEqualStrings("https://router.example.com/v1/chat/completions", spec.url);
    try std.testing.expectEqualStrings("MYROUTER_API_KEY", spec.env_key);
}

const example_config =
    \\{"id":"custom","base_url":"http://127.0.0.1:9/v1","env_key":"TEST_ROUTER_KEY","default_model":"org/model:route"
;

test "router limits accept positive integers and reject an output larger than the window" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const legacy = try parse(arena, example_config ++ "}");
    try std.testing.expectEqual(null, legacy.default_limits.context_window);
    try std.testing.expectEqual(null, legacy.default_limits.max_output_tokens);
    try std.testing.expectEqual(null, legacy.default_limits.raw_reasoning_limit_bytes);
    inline for (.{ "0", "-1", "true", "\"8192\"", "null", "2.5", "524289", "4294967296" }) |value| {
        try std.testing.expectError(error.InvalidReasoningLimit, parse(arena, example_config ++ ",\"raw_reasoning_limit_bytes\":" ++ value ++ "}"));
    }
    const equal = try parse(arena, example_config ++ ",\"context_window\":1048576,\"max_output_tokens\":1048576}");
    try std.testing.expectEqual(1_048_576, equal.default_limits.max_output_tokens.?);
    inline for (.{ "0", "-1", "true", "\"12000\"", "null", "2.5", "4294967296" }) |value| {
        try std.testing.expectError(error.InvalidTokenLimit, parse(arena, example_config ++ ",\"context_window\":" ++ value ++ "}"));
        try std.testing.expectError(error.InvalidTokenLimit, parse(arena, example_config ++ ",\"max_output_tokens\":" ++ value ++ "}"));
    }
    try std.testing.expectError(error.OutputExceedsContext, parse(arena, example_config ++ ",\"context_window\":8192,\"max_output_tokens\":8193}"));
    try std.testing.expectError(error.InvalidEffortMode, parse(arena, example_config ++ ",\"reasoning_effort_only\":\"true\"}"));
}

test "router limits and explicit config path survive catalog refresh and model changes" {
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const original_router = provider.additional_router;
    const original_models = pricing.active_model_table;
    defer {
        provider.additional_router = original_router;
        pricing.active_model_table = original_models;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const file = try std.fs.path.join(arena, &.{ directory, "router.json" });
    try std.testing.expectError(error.AbsolutePathRequired, load(io, arena, "router.json"));
    try std.testing.expectError(error.FileNotFound, load(io, arena, file));
    try tmp.dir.writeFile(io, .{ .sub_path = "router.json", .data = example_config ++ ",\"context_window\":123457,\"max_output_tokens\":76543,\"raw_reasoning_limit_bytes\":524288}" });
    try load(io, arena, file);
    const spec = provider.additional_router.?;
    var keys: provider.Keys = .{ .values = @splat(null) };
    try std.testing.expect(keys.set(spec.id, "fake-key", .environment));
    try std.testing.expectEqual(123_457, pricing.contextFor(spec.id, spec.default_model));
    const catalog = @import("router_catalog.zig");
    const rows = [_]pricing.ModelInfo{
        .{ .provider = spec.id, .name = "another", .context = 8192 },
        .{ .provider = spec.id, .name = spec.default_model, .context = 999999 },
    };
    for (1..3) |count| {
        try std.testing.expect(catalog.activate(arena, spec, rows[0..count]));
        try std.testing.expectEqual(123_457, pricing.contextFor(spec.id, spec.default_model));
        const selected = try keys.providerById(spec.id, spec.default_model);
        try std.testing.expectEqual(123_457, selected.context);
        try std.testing.expectEqual(76_543, selected.max_output_tokens.?);
        try std.testing.expectEqual(524_288, selected.raw_reasoning_limit_bytes.?);
        const switched = selected.withModel("another");
        try std.testing.expectEqual(8192, switched.context);
        try std.testing.expectEqual(null, switched.max_output_tokens);
        try std.testing.expectEqual(null, switched.raw_reasoning_limit_bytes);
        try std.testing.expectEqual(524_288, switched.withModel(spec.default_model).raw_reasoning_limit_bytes.?);
        try std.testing.expectEqual(76_543, switched.withModel(spec.default_model).max_output_tokens.?);
    }
}

test "router limits reach both chat token fields and bounded helper requests" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const original_router = provider.additional_router;
    defer provider.additional_router = original_router;
    const spec = try parse(arena,
        \\{"id":"custom","base_url":"http://127.0.0.1:9/v1","env_key":"TEST_ROUTER_KEY",
        \\"default_model":"deepseek-org/test:route","reasoning_effort_only":true,"max_output_tokens":76543}
    );
    provider.additional_router = spec;
    const fixture = @import("agent_compact_test_support.zig");
    var agent = fixture.subAgent(arena, false);
    const keys: provider.Keys = .{ .values = @splat(null) };
    agent.provider = keys.build(spec, "key", spec.default_model);
    agent.messages = try fixture.msg1(arena, "user", "hello");
    agent.reasoning = .low;
    for ([_]bool{ false, true }) |retry| {
        agent.cap_new = retry;
        const raw = try agent.buildBody(null, false, false, false);
        const body = (try std.json.parseFromSliceLeaky(Value, arena, raw, .{})).object;
        try std.testing.expectEqual(76_543, body.get(if (retry) "max_completion_tokens" else "max_tokens").?.integer);
        try std.testing.expectEqualStrings("low", body.get("reasoning_effort").?.string);
        try std.testing.expect(body.get("thinking") == null);
    }
    const rlm = @import("rlm_query.zig");
    for ([_]u32{ 76_543, 96 }) |limit| {
        agent.provider.max_output_tokens = limit;
        const raw = try rlm.buildBody(arena, agent.provider, "hello");
        const body = (try std.json.parseFromSliceLeaky(Value, arena, raw, .{})).object;
        try std.testing.expectEqual(@min(limit, rlm.max_out_tokens), body.get("max_tokens").?.integer);
    }
}
