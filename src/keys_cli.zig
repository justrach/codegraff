//! API-key storage + the `graff key` CLI + OpenAI-compatible model listing.
//! Split out of main.zig (600-line goal, #123).
//!
//! Safe API-key store: on macOS, keys live in the login Keychain (service
//! "simple-harness", account=provider id) via the `security` CLI — never on
//! disk in plaintext. Other platforms use ~/.simple-harness-keys.json: mode
//! 0600 on POSIX, while Windows inherits the home directory's ACL because Zig
//! 0.17 exposes no portable API for installing an owner-only DACL.
//! `harness key set <provider> <key>` writes;
//! startup reads the selected provider first (env always wins), then fills the
//! remaining providers when a picker, switch, resume, or fallback needs them.
//!
//! storeKey stays pub — commands_model.zig and pickers.zig back-import it as
//! `main_mod.storeKey`; isLocalUrl/openAiModelsUrl/fetchOpenAIModels stay pub
//! for the same reason (commands_model.zig's local-server model picker).

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const credential_store = @import("credential_store.zig");
const main_mod = @import("main.zig");
const provider_mod = @import("provider.zig");
const provider_specs = provider_mod.provider_specs;

const util = @import("util.zig");
const strFieldObj = util.strFieldObj;

/// True for a provider served by a local server (LM Studio, mlx-lm) on the
/// loopback host — these expose a live, user-controlled model set.
pub fn isLocalUrl(url: []const u8) bool {
    return std.mem.indexOf(u8, url, "127.0.0.1") != null or std.mem.indexOf(u8, url, "localhost") != null;
}

/// Derive the OpenAI-compatible `/v1/models` URL from a provider's chat URL
/// (`…/v1/chat/completions` → `…/v1/models`).
pub fn openAiModelsUrl(arena: Allocator, chat_url: []const u8) []const u8 {
    const suffix = "/chat/completions";
    if (std.mem.endsWith(u8, chat_url, suffix))
        return std.fmt.allocPrint(arena, "{s}/models", .{chat_url[0 .. chat_url.len - suffix.len]}) catch chat_url;
    return chat_url;
}

/// GET an OpenAI-compatible `/v1/models` endpoint and return every model id it
/// advertises (arena-owned), or an empty slice on any failure. Lets `/model
/// <local-provider>` list what a local server (LM Studio :1234, mlx-lm :8080)
/// actually has loaded instead of a baked-in name.
pub fn fetchOpenAIModels(io: Io, gpa: Allocator, arena: Allocator, models_url: []const u8, key: []const u8) [][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var aw: Io.Writer.Allocating = .init(arena);
    const bearer = std.fmt.allocPrint(arena, "Bearer {s}", .{key}) catch return list.items;
    const extra = [_]std.http.Header{
        .{ .name = "authorization", .value = bearer },
        .{ .name = "Accept", .value = "application/json" },
    };
    const res = client.fetch(.{
        .location = .{ .url = models_url },
        .method = .GET,
        .response_writer = &aw.writer,
        .extra_headers = &extra,
    }) catch return list.items;
    if (@backingInt(res.status) != 200) return list.items;
    const v = std.json.parseFromSliceLeaky(Value, arena, aw.writer.buffered(), .{ .allocate = .alloc_always }) catch return list.items;
    if (v != .object) return list.items;
    const data = v.object.get("data") orelse return list.items;
    if (data != .array) return list.items;
    for (data.array.items) |item| {
        if (item != .object) continue;
        if (strFieldObj(item.object, "id")) |id| if (id.len > 0)
            list.append(arena, arena.dupe(u8, id) catch continue) catch {};
    }
    return list.toOwnedSlice(arena) catch list.items;
}

test "openAiModelsUrl derives /v1/models from the chat URL; isLocalUrl flags loopback" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectEqualStrings("http://127.0.0.1:1234/v1/models", openAiModelsUrl(a.allocator(), "http://127.0.0.1:1234/v1/chat/completions"));
    try std.testing.expectEqualStrings("http://127.0.0.1:8080/v1/models", openAiModelsUrl(a.allocator(), "http://127.0.0.1:8080/v1/chat/completions"));
    try std.testing.expect(isLocalUrl("http://127.0.0.1:1234/v1/chat/completions"));
    try std.testing.expect(isLocalUrl("http://localhost:1234/v1/chat/completions"));
    try std.testing.expect(!isLocalUrl("https://api.openai.com/v1/chat/completions"));
}

const keychain_service = "simple-harness";
const keys_file = ".simple-harness-keys.json";

/// User home directory env value: $HOME, or %USERPROFILE% on Windows (which has
/// no HOME). Key storage, sessions, history, login credentials, and saved model
/// all hang off this, so the Windows fallback is what makes them work there.
pub fn homeEnv(env: anytype) ?[]const u8 {
    return homeEnvFor(env, builtin.os.tag == .windows);
}

fn homeEnvFor(env: anytype, windows: bool) ?[]const u8 {
    // Empty overrides are not homes: on Windows they must not hide the
    // profile directory or send credential paths to the root of a drive.
    if (env.get("HOME")) |h| if (h.len > 0) return h;
    if (windows) {
        if (env.get("USERPROFILE")) |h| if (h.len > 0) return h;
    }
    return null;
}

const KeychainLookup = union(enum) { found: []const u8, missing, transient };

/// `security` exits 44 (errSecItemNotFound) when no item exists. Any other
/// failure (spawn error, busy securityd while several sessions start at once)
/// says nothing about whether the key is stored.
fn keychainLookup(io: Io, arena: Allocator, provider: []const u8) KeychainLookup {
    var child = std.process.spawn(io, .{
        .argv = &.{ "security", "find-generic-password", "-s", keychain_service, "-a", provider, "-w" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return .transient;
    const out: ?[]u8 = if (child.stdout) |f| read: {
        var rbuf: [8 * 1024]u8 = undefined;
        var fr = f.readerStreaming(io, &rbuf);
        break :read fr.interface.allocRemaining(arena, .limited(64 * 1024)) catch null;
    } else null;
    const term = child.wait(io) catch return .transient;
    const key = std.mem.trim(u8, out orelse "", " \t\r\n");
    if (key.len > 0) return .{ .found = key };
    return if (term == .exited and (term.exited == 0 or term.exited == 44)) .missing else .transient;
}

/// True only when `security` says no item of our service exists at all
/// (errSecItemNotFound). A per-provider lookup adds `-a` to the same query, so
/// each one would miss too. Any other outcome falls back to those lookups.
fn keychainHasNone(io: Io) bool {
    var child = std.process.spawn(io, .{
        .argv = &.{ "security", "find-generic-password", "-s", keychain_service },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return term == .exited and term.exited == 44;
}

/// How many Keychain lookups `loadMissingStoredKeys` would start for `scope`.
fn keychainLookups(keys: provider_mod.Keys, scope: StoredKeyScope) usize {
    var n: usize = 0;
    for (provider_specs, keys.values, 0..) |spec, value, i| {
        if (value == null and scope.includes(i, spec.id)) n += 1;
    }
    if (provider_mod.additional_router) |spec| {
        if (keys.router_value == null and scope.includesRouter(spec.id)) n += 1;
    }
    return n;
}

test "ADR 0381: the Keychain gate runs only where it saves lookups" {
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    const all: StoredKeyScope = .all;
    try std.testing.expect(keychainLookups(keys, all) >= provider_specs.len);
    try std.testing.expectEqual(@as(usize, 1), keychainLookups(keys, .{ .provider = provider_specs[0].id }));
    for (provider_specs, &keys.values) |_, *value| value.* = "set";
    try std.testing.expectEqual(@as(usize, 0), keychainLookups(keys, .{ .provider = provider_specs[0].id }));
}

test "homeEnv: Windows finds shared login credentials without a nonempty HOME" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{
        .sub_path = ".simple-harness-codegraff.json",
        .data = "{\"api_key\":\"cg_sk_profile_fixture\"}",
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const profile = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var env = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer env.deinit();
    try env.put("USERPROFILE", profile);
    for ([_]?[]const u8{ null, "" }) |home| {
        if (home) |value| try env.put("HOME", value);
        const resolved = homeEnvFor(env, true).?;
        try std.testing.expectEqualStrings(profile, resolved);
        try std.testing.expectEqualStrings("cg_sk_profile_fixture", @import("oauth_codegraff.zig").loadKey(io, arena, resolved).?);
        if (builtin.os.tag == .windows) try std.testing.expectEqualStrings(resolved, homeEnv(env).?);
    }
}

test "homeEnv: nonempty HOME takes precedence on every platform" {
    var env = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "override home");
    try env.put("USERPROFILE", "profile home");
    for ([_]bool{ false, true }) |windows| {
        try std.testing.expectEqualStrings("override home", homeEnvFor(env, windows).?);
    }
    try std.testing.expectEqualStrings("override home", homeEnv(env).?);
}

test "homeEnv: missing homes stay absent and Unix ignores USERPROFILE" {
    var env = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer env.deinit();
    for ([_]?[]const u8{ null, "" }) |home| {
        if (home) |value| try env.put("HOME", value);
        _ = env.remove("USERPROFILE");
        for ([_]?[]const u8{ null, "" }) |profile| {
            if (profile) |value| try env.put("USERPROFILE", value);
            try std.testing.expect(homeEnvFor(env, true) == null);
            try std.testing.expect(homeEnvFor(env, false) == null);
        }
        try env.put("USERPROFILE", "profile home");
        try std.testing.expect(homeEnvFor(env, false) == null);
    }
}

fn readKeysJson(io: Io, arena: Allocator, home: []const u8) ?std.json.ObjectMap {
    if (home.len == 0) return null;
    const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ home, keys_file }) catch return null;
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch return null;
    const v = std.json.parseFromSliceLeaky(Value, arena, data, .{ .allocate = .alloc_always }) catch return null;
    return if (v == .object) v.object else null;
}

fn loadFileKey(io: Io, arena: Allocator, home: []const u8, provider: []const u8) ?[]const u8 {
    const obj = readKeysJson(io, arena, home) orelse return null;
    if (obj.get(provider)) |k| if (k == .string and k.string.len > 0) return k.string;
    return null;
}

fn loadKeychainKey(io: Io, arena: Allocator, provider: []const u8) ?[]const u8 {
    // A transient miss drops a stored key for the whole session, so retry
    // once. Only errSecItemNotFound is a definite absence; it costs one
    // lookup, keeping keyless providers as cheap as before.
    for (0..2) |_| switch (keychainLookup(io, arena, provider)) {
        .found => |key| return key,
        .missing => return null,
        .transient => {},
    };
    return null;
}

pub fn storeKey(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, provider: []const u8, key: []const u8) bool {
    if (builtin.os.tag == .macos) {
        var child = std.process.spawn(io, .{
            .argv = &.{ "security", "add-generic-password", "-U", "-s", keychain_service, "-a", provider, "-w", key },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return false;
        const term = child.wait(io) catch return false;
        return term == .exited and term.exited == 0;
    }
    // Non-macOS: merge into one JSON file. POSIX uses 0600; Windows inherits
    // the home directory ACL because Io.File.Permissions has no ACL semantics.
    _ = gpa;
    const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ home, keys_file }) catch return false;
    var obj: std.json.ObjectMap = readKeysJson(io, arena, home) orelse .empty;
    obj.put(arena, provider, .{ .string = key }) catch return false;
    var aw: Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    s.write(Value{ .object = obj }) catch return false;
    // Atomic + private on POSIX: this is a read-modify-write of EVERY
    // provider's key, so a truncate-in-place that dies mid-write does not lose
    // one key, it loses all of them at once. The old POSIX createFile took the
    // umask default, which could leave API keys world-readable.
    credential_store.replaceFile(io, Io.Dir.cwd(), path, aw.writer.buffered(), credential_store.private_file) catch return false;
    return true;
}

pub fn loadStoredKey(io: Io, arena: Allocator, home: []const u8, provider: []const u8) ?[]const u8 {
    if (loadFileKey(io, arena, home, provider)) |key| return key;
    if (builtin.os.tag == .macos) return loadKeychainKey(io, arena, provider);
    return null;
}

test "file-backed key store merges and loads keys on its live platforms" {
    if (builtin.os.tag == .macos) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = home_buf[0..try tmp.dir.realPath(io, &home_buf)];

    try std.testing.expect(storeKey(io, std.testing.allocator, arena, home, "openai", "sk-first"));
    try std.testing.expect(storeKey(io, std.testing.allocator, arena, home, "anthropic", "sk-second"));
    try std.testing.expectEqualStrings("sk-first", loadStoredKey(io, arena, home, "openai").?);
    try std.testing.expectEqualStrings("sk-second", loadStoredKey(io, arena, home, "anthropic").?);

    if (Io.File.Permissions.has_executable_bit) {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ home, keys_file });
        const mode = (try Io.Dir.cwd().statFile(io, path, .{})).permissions.toMode() & 0o777;
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), mode);
    }
}

test "file-backed key store preserves keys across repeated read-modify-writes" {
    if (builtin.os.tag == .macos) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = home_buf[0..try tmp.dir.realPath(io, &home_buf)];

    try std.testing.expect(storeKey(io, std.testing.allocator, arena, home, "openai", "sk-openai-initial"));
    try std.testing.expect(storeKey(io, std.testing.allocator, arena, home, "anthropic", "sk-anthropic-initial"));
    try std.testing.expect(storeKey(io, std.testing.allocator, arena, home, "deepseek", "sk-deepseek-initial"));

    // Each update rereads the file produced by the preceding update. Checking
    // after every pass catches a lost unrelated provider at the exact write
    // that drops it, rather than only observing the final state.
    for (0..8) |round| {
        const openai_key = try std.fmt.allocPrint(arena, "sk-openai-{d}", .{round});
        const anthropic_key = try std.fmt.allocPrint(arena, "sk-anthropic-{d}", .{round});
        try std.testing.expect(storeKey(io, std.testing.allocator, arena, home, "openai", openai_key));
        try std.testing.expect(storeKey(io, std.testing.allocator, arena, home, "anthropic", anthropic_key));
        try std.testing.expectEqualStrings(openai_key, loadStoredKey(io, arena, home, "openai").?);
        try std.testing.expectEqualStrings(anthropic_key, loadStoredKey(io, arena, home, "anthropic").?);
        try std.testing.expectEqualStrings("sk-deepseek-initial", loadStoredKey(io, arena, home, "deepseek").?);
    }

    if (Io.File.Permissions.has_executable_bit) {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ home, keys_file });
        const mode = (try Io.Dir.cwd().statFile(io, path, .{})).permissions.toMode() & 0o777;
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), mode);
    }
}

pub const StoredKeyScope = union(enum) {
    all,
    provider: []const u8,
    mask: [provider_specs.len]bool,

    pub fn includes(scope: StoredKeyScope, index: usize, provider_id: []const u8) bool {
        return switch (scope) {
            .all => true,
            .provider => |id| std.mem.eql(u8, id, provider_id),
            .mask => |mask| mask[index],
        };
    }

    pub fn includesRouter(scope: StoredKeyScope, provider_id: []const u8) bool {
        return switch (scope) {
            .all => true,
            .provider => |id| std.mem.eql(u8, id, provider_id),
            .mask => false,
        };
    }
};

fn loadStoredKeyTask(io: Io, gpa: Allocator, provider_id: []const u8) ?[]u8 {
    var task_arena = std.heap.ArenaAllocator.init(gpa);
    defer task_arena.deinit();
    const key = loadKeychainKey(io, task_arena.allocator(), provider_id) orelse return null;
    return gpa.dupe(u8, key) catch null;
}

fn fillFromKeysFile(io: Io, arena: Allocator, home: []const u8, keys: *provider_mod.Keys, scope: StoredKeyScope) void {
    const obj = readKeysJson(io, arena, home) orelse return;
    for (provider_specs, &keys.values, &keys.sources, 0..) |spec, *value, *source, i| {
        if (value.* != null or !scope.includes(i, spec.id)) continue;
        const stored = obj.get(spec.id) orelse continue;
        if (stored != .string or stored.string.len == 0) continue;
        value.* = stored.string;
        source.* = .stored;
    }
    if (provider_mod.additional_router) |spec| {
        if (keys.router_value == null and scope.includesRouter(spec.id)) {
            const stored = obj.get(spec.id) orelse return;
            if (stored == .string and stored.string.len > 0) {
                keys.router_value = stored.string;
                keys.router_source = .stored;
            }
        }
    }
}

/// Fill selected missing credential slots. Checks `~/.simple-harness-keys.json`
/// first across all platforms (for non-macOS installs and ACP hosts writing
/// `0600` key files), then on macOS concurrently fills remaining gaps from
/// per-provider Keychain items.
pub fn loadMissingStoredKeys(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, keys: *provider_mod.Keys, scope: StoredKeyScope) void {
    fillFromKeysFile(io, arena, home, keys, scope);
    if (builtin.os.tag == .macos) {
        // ADR 0381: one lookup by service alone answers "none stored" for every
        // provider at once; only a hit (or an unclear answer) pays per provider.
        if (keychainLookups(keys.*, scope) > 1 and keychainHasNone(io)) return;
        var futures: [provider_specs.len]?Io.Future(?[]u8) = @splat(null);
        for (provider_specs, keys.values, 0..) |spec, value, i| {
            if (value != null or !scope.includes(i, spec.id)) continue;
            const task_args = .{ io, gpa, spec.id };
            futures[i] = io.concurrent(loadStoredKeyTask, task_args) catch
                io.async(loadStoredKeyTask, task_args);
        }
        for (&futures, &keys.values, &keys.sources) |*maybe_future, *value, *source| {
            const owned = if (maybe_future.*) |*future| future.await(io) orelse continue else continue;
            value.* = arena.dupe(u8, owned) catch null;
            gpa.free(owned);
            if (value.* != null) source.* = .stored;
        }
        if (provider_mod.additional_router) |spec| {
            if (keys.router_value == null and scope.includesRouter(spec.id)) {
                keys.router_value = loadKeychainKey(io, arena, spec.id);
                if (keys.router_value != null) keys.router_source = .stored;
            }
        }
    }
}

test "StoredKeyScope selects all, one provider, or an exact mask and reads keys file on all platforms" {
    const all: StoredKeyScope = .all;
    try std.testing.expect(all.includes(0, provider_specs[0].id));
    const one: StoredKeyScope = .{ .provider = "deepseek" };
    try std.testing.expect(one.includes(2, "deepseek"));
    try std.testing.expect(!one.includes(1, "codegraff"));
    var mask: [provider_specs.len]bool = @splat(false);
    mask[1] = true;
    const selected: StoredKeyScope = .{ .mask = mask };
    try std.testing.expect(selected.includes(1, "codegraff"));
    try std.testing.expect(!selected.includes(2, "deepseek"));

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = keys_file, .data = "{\"openai\":\"sk-file-openai\",\"deepseek\":\"sk-file-ds\"}" });
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = home_buf[0..try tmp.dir.realPath(io, &home_buf)];
    try std.testing.expectEqualStrings("sk-file-openai", loadStoredKey(io, arena, home, "openai").?);
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    fillFromKeysFile(io, arena, home, &keys, one);
    try std.testing.expectEqualStrings("sk-file-ds", keys.get("deepseek").?);
    try std.testing.expect(keys.get("openai") == null);
}

/// `harness key set <provider> <key>` / `harness key list` — manage the safe
/// key store. Validates the provider id against built-ins plus the optional
/// workspace router.
pub fn keyCommand(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, args: []const []const u8) !void {
    var obuf: [4096]u8 = undefined;
    var ow = Io.File.stdout().writer(io, &obuf);
    var ebuf: [1024]u8 = undefined;
    var ew = Io.File.stderr().writer(io, &ebuf);
    const code = try keyCommandTo(io, gpa, arena, home, args, &ow.interface, &ew.interface);
    try ow.interface.flush();
    try ew.interface.flush();
    if (code != 0) std.process.exit(code);
}

/// `graff key …` against explicit writers: reports on `out`, usage errors and
/// failures on `err`; returns the exit status (ADR 0374: usage/failure is 1).
pub fn keyCommandTo(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len == 0 or std.mem.eql(u8, args[0], "list")) {
        var stored_keys: provider_mod.Keys = .{ .values = @splat(null) };
        loadMissingStoredKeys(io, gpa, arena, home, &stored_keys, .all);
        try out.writeAll("provider        env var               stored\n");
        for (0..provider_mod.specCount()) |i| {
            const spec = provider_mod.specAt(i).?;
            const stored = stored_keys.get(spec.id) != null;
            try out.print("  {s:<14}{s:<22}{s}\n", .{ spec.id, spec.env_key, if (stored) "yes" else "—" });
        }
        return 0;
    }
    if (std.mem.eql(u8, args[0], "set")) {
        if (args.len < 3) {
            try err.writeAll("usage: graff key set <provider> <key>\n");
            return 1;
        }
        const provider = args[1];
        const key = args[2];
        const spec = provider_mod.specFor(provider) orelse {
            try err.print("unknown provider '{s}' — `graff key list` shows the valid ids\n", .{provider});
            return 1;
        };
        if (storeKey(io, gpa, arena, home, spec.id, key)) {
            const where = if (builtin.os.tag == .macos) "macOS Keychain" else "~/" ++ keys_file;
            try out.print("✓ stored {s} key in the {s}\n", .{ spec.id, where });
            return 0;
        }
        try err.writeAll("✗ failed to store key\n");
        return 1;
    }
    try err.writeAll("usage: graff key set <provider> <key>  |  graff key list\n");
    return 1;
}

test "graff key: usage errors and unknown providers go to stderr with status 1, before any store" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const []const u8{ &.{"bogus"}, &.{"set"}, &.{ "set", "openai" }, &.{ "set", "no-such-provider", "k" } }) |argv| {
        var out: Io.Writer.Allocating = .init(arena);
        var err: Io.Writer.Allocating = .init(arena);
        // HOME "" guarantees nothing could be written even if a path regressed.
        const code = try keyCommandTo(std.testing.io, std.testing.allocator, arena, "", argv, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 1), code);
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
        try std.testing.expect(err.written().len > 0);
    }
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    _ = try keyCommandTo(std.testing.io, std.testing.allocator, arena, "", &.{ "set", "no-such-provider", "k" }, &out.writer, &err.writer);
    // The hint names the CLI command, not a REPL slash command.
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "graff key list") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "/models") == null);
}

/// Load (or create on first run) a 32-hex-char anonymous id at ~/<fname>.
/// All-zero id when HOME is missing or the file can't be created.
pub fn loadOrCreateId(io: Io, gpa: Allocator, home: []const u8, fname: []const u8) [32]u8 {
    var id: [32]u8 = @splat('0');
    if (home.len == 0) return id;
    var pbuf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ home, fname }) catch return id;
    existing: {
        const data = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64)) catch break :existing;
        defer gpa.free(data);
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (trimmed.len != 32) break :existing;
        for (trimmed) |c| switch (c) { // lowercase hex only, like the writer
            '0'...'9', 'a'...'f' => {},
            else => break :existing,
        };
        @memcpy(&id, trimmed);
        return id;
    }
    var raw: [16]u8 = undefined;
    io.random(&raw);
    id = std.fmt.bytesToHex(raw, .lower);
    const f = Io.Dir.cwd().createFile(io, path, .{}) catch return id;
    defer f.close(io);
    var wbuf: [64]u8 = undefined;
    var fw = f.writer(io, &wbuf);
    fw.interface.print("{s}\n", .{&id}) catch return id;
    fw.interface.flush() catch return id;
    return id;
}
