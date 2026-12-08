//! `graff models` — the model-catalog CLI and the models.dev refresh cache.
//!
//! Codex account models use an authenticated five-minute cache. Startup accepts
//! the local snapshot without network I/O; explicit model surfaces refresh it.
//! `graff models` prints the effective catalog and `graff models refresh`
//! refreshes Codex plus models.dev metadata. Missing caches use baked rows.
//! Cache: ~/.codegraff/models.json, falling back to ~/.codegraff-models.json.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const pricing = @import("pricing.zig");
const pricing_db = @import("pricing_db.zig"); // #557: the LiteLLM price sheet refreshes on the same beat as models.dev
const util = @import("util.zig");
const strFieldObj = util.strFieldObj;
const provider = @import("provider.zig"); // g_codex_url_override: keep /models discovery on the same origin as the overridden responses endpoint
const kimi_catalog = @import("kimi_catalog.zig");
const cache_tests = @import("models_cache_tests.zig");
const credential_store = @import("credential_store.zig");

const models_dev_url = "https://models.dev/api.json";
const codex_models_url = "https://chatgpt.com/backend-api/codex/models";
pub const codex_cache_ttl_ms: i64 = 5 * 60 * 1000;
// The Codex backend filters /models by client_version. Official openai/codex
// sends its compiled package version, not another Codex installation on PATH.
// This is the newest protocol Graff has verified; a newer installed/native version
// may raise it, but an older one must never hide models Graff supports.
// Verified through gpt-6.2-sol and gpt-6.2-astra.
pub const codex_client_version_floor = "0.170.0";
pub var codex_catalog_source: []const u8 = "baked offline fallback";

/// Session-owned cache-first loader, invalidated after in-session login.
pub const LazyCodexCatalog = struct {
    codex_home: []const u8,
    loaded: bool = false,
    online_loaded: bool = false,
    pub fn ensureCached(self: *LazyCodexCatalog, io: Io, gpa: Allocator, arena: Allocator, home: []const u8, token: []const u8, account: []const u8) void {
        if (self.loaded) return;
        loadCodexCatalog(io, gpa, arena, home, self.codex_home, token, account, false, false);
        self.loaded = true;
    }
    pub noinline fn ensure(self: *LazyCodexCatalog, io: Io, gpa: Allocator, arena: Allocator, home: []const u8, token: []const u8, account: []const u8) void {
        if (self.online_loaded) return;
        loadCodexCatalog(io, gpa, arena, home, self.codex_home, token, account, false, true);
        self.loaded = true;
        self.online_loaded = true;
    }
    pub fn invalidate(self: *LazyCodexCatalog) void {
        self.loaded = false;
        self.online_loaded = false;
    }
};

/// models.dev provider ids to trust FIRST when a model id appears under
/// several providers — a vendor's own listing beats a reseller's markup
/// (models.dev keys resellers like requesty/openrouter/vercel alongside the
/// canonical labs). Names not found here fall back to an any-provider scan.
const canonical_providers = [_][]const u8{
    "openai",       "anthropic", "deepseek", "xai",     "zai",
    "z-ai",         "zhipuai",   "google",   "minimax", "moonshotai",
    "moonshot",     "mistral",   "meta",     "xiaomi",  "cerebras",
    "fireworks-ai", "fireworks", "alibaba",
};

/// One refreshed metadata row — the subset of a models.dev model we cache.
const Meta = struct { name: []const u8, context: u64, in: f64, out: f64, cache: f64 };

/// Read a JSON number field as f64 (models.dev costs are floats, windows ints).
fn numField(obj: std.json.ObjectMap, name: []const u8) ?f64 {
    const v = obj.get(name) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Non-negative integer field as u64 (0 when absent / negative / wrong type).
fn u64Field(obj: std.json.ObjectMap, name: []const u8) u64 {
    const v = obj.get(name) orelse return 0;
    return switch (v) {
        .integer => |i| if (i > 0) @intCast(i) else 0,
        .float => |f| if (f > 0) @intFromFloat(f) else 0,
        else => 0,
    };
}

fn dirPath(arena: Allocator, home: []const u8) []const u8 {
    return std.fmt.allocPrint(arena, "{s}/.codegraff/models.json", .{home}) catch "";
}
fn flatPath(arena: Allocator, home: []const u8) []const u8 {
    return std.fmt.allocPrint(arena, "{s}/.codegraff-models.json", .{home}) catch "";
}

pub fn codexDirPath(arena: Allocator, home: []const u8) []const u8 {
    return std.fmt.allocPrint(arena, "{s}/.codegraff/codex-models.json", .{home}) catch "";
}
pub fn codexFlatPath(arena: Allocator, home: []const u8) []const u8 {
    return std.fmt.allocPrint(arena, "{s}/.codegraff-codex-models.json", .{home}) catch "";
}
pub fn nativeCodexPath(arena: Allocator, codex_home: []const u8) []const u8 {
    return std.fmt.allocPrint(arena, "{s}/models_cache.json", .{codex_home}) catch "";
}

pub const CodexSnapshot = struct {
    models: []const pricing.ModelInfo,
    client_version: []const u8 = "",
    fetched_at_ms: i64 = 0,
};

fn validModelSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > 256) return false;
    for (slug) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '/')) return false;
    return true;
}

/// Accepts both Codex's native cache/remote shape (`slug`, `context_window`)
/// and graff's compact cache shape (`name`, `context`). Hidden models stay out
/// of user-facing routing and pickers, matching Codex's ModelPreset behavior.
pub fn parseCodexSnapshot(arena: Allocator, data: []const u8) ?CodexSnapshot {
    const v = std.json.parseFromSliceLeaky(Value, arena, data, .{ .allocate = .alloc_always }) catch return null;
    if (v != .object) return null;
    const arr = v.object.get("models") orelse return null;
    if (arr != .array) return null;
    var rows: std.ArrayList(pricing.ModelInfo) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        if (strFieldObj(item.object, "visibility")) |visibility|
            if (!std.mem.eql(u8, visibility, "list")) continue;
        const slug = strFieldObj(item.object, "name") orelse strFieldObj(item.object, "slug") orelse continue;
        if (!validModelSlug(slug)) continue;
        var duplicate = false;
        for (rows.items) |row| if (std.mem.eql(u8, row.name, slug)) {
            duplicate = true;
        };
        if (duplicate) continue;
        var context = u64Field(item.object, "context");
        if (context == 0) context = u64Field(item.object, "context_window");
        context = pricing.effectiveSubscriptionCatalogContext(slug, context, u64Field(item.object, "max_context_window"));
        if (context == 0) context = pricing.codex_context_window;
        rows.append(arena, .{
            .provider = "codex",
            .name = arena.dupe(u8, slug) catch continue,
            .context = context,
            .default_effort = @import("effort_route.zig").catalogLevel(arena, item.object, &.{ "default_effort", "default_reasoning_level" }, &@import("effort_route.zig").effort_levels),
            .default_verbosity = @import("effort_route.zig").catalogLevel(arena, item.object, &.{"default_verbosity"}, &@import("effort_route.zig").verbosity_levels),
            .supports_ultrafast = @import("service_tier.zig").jsonAdvertisesUltrafast(item.object),
        }) catch continue;
    }
    const models = rows.toOwnedSlice(arena) catch return null;
    if (models.len == 0) return null;
    return .{
        .models = models,
        .client_version = strFieldObj(v.object, "client_version") orelse "",
        .fetched_at_ms = util.intFieldObj(v.object, "fetched_at_ms", 0),
    };
}

pub fn readSmall(io: Io, arena: Allocator, path: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024)) catch null;
}

pub fn installedCodexVersion(io: Io, arena: Allocator) ?[]const u8 {
    var child = std.process.spawn(io, .{
        .argv = &.{ "codex", "--version" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    defer _ = child.wait(io) catch {};
    const f = child.stdout orelse return null;
    var rbuf: [1024]u8 = undefined;
    var fr = f.readerStreaming(io, &rbuf);
    const output = fr.interface.allocRemaining(arena, .limited(8 * 1024)) catch return null;
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    const at = std.mem.lastIndexOfAny(u8, trimmed, " \t") orelse return null;
    const version = std.mem.trim(u8, trimmed[at + 1 ..], " \t");
    if (version.len == 0 or !std.ascii.isDigit(version[0]) or std.mem.indexOfScalar(u8, version, '.') == null) return null;
    return version;
}

fn codexVersionParts(version: []const u8) ?[3]u32 {
    var it = std.mem.splitScalar(u8, version, '.');
    const major = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const minor = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const patch_raw = it.next() orelse return null;
    const patch_end = std.mem.indexOfAny(u8, patch_raw, "-+") orelse patch_raw.len;
    const patch = std.fmt.parseInt(u32, patch_raw[0..patch_end], 10) catch return null;
    return .{ major, minor, patch };
}

pub fn newerCodexVersion(candidate: []const u8, current: []const u8) []const u8 {
    const a = codexVersionParts(candidate) orelse return current;
    const b = codexVersionParts(current) orelse return candidate;
    for (a, b) |av, bv| {
        if (av > bv) return candidate;
        if (av < bv) return current;
    }
    return current;
}

pub fn effectiveCodexVersion(installed: ?[]const u8, native: ?CodexSnapshot) []const u8 {
    var version: []const u8 = codex_client_version_floor;
    if (installed) |candidate| version = newerCodexVersion(candidate, version);
    if (native) |snapshot| version = newerCodexVersion(snapshot.client_version, version);
    return version;
}

pub fn snapshotMatchesVersion(snapshot: CodexSnapshot, version: []const u8) bool {
    return std.mem.eql(u8, snapshot.client_version, version);
}

/// The /models discovery endpoint: chatgpt.com by default; when GRAFF_CODEX_URL
/// overrides the responses endpoint, discovery follows that origin
/// (scheme://host[:port] + /backend-api/codex/models) so a localhost mock is
/// never bypassed for a live chatgpt.com fetch — a mock without /models just
/// falls back to cache/baked rows via the non-200 path.
fn codexModelsUrl(arena: Allocator) []const u8 {
    const override = provider.g_codex_url_override orelse return codex_models_url;
    const scheme_end = std.mem.indexOf(u8, override, "://") orelse return codex_models_url;
    const path_start = std.mem.indexOfScalarPos(u8, override, scheme_end + 3, '/') orelse override.len;
    return std.fmt.allocPrint(arena, "{s}/backend-api/codex/models", .{override[0..path_start]}) catch codex_models_url;
}

pub fn fetchCodexSnapshot(io: Io, gpa: Allocator, arena: Allocator, token: []const u8, account: []const u8, version: []const u8) ?CodexSnapshot {
    if (token.len == 0 or account.len == 0 or version.len == 0) return null;
    const url = std.fmt.allocPrint(arena, "{s}?client_version={s}", .{ codexModelsUrl(arena), version }) catch return null;
    const bearer = std.fmt.allocPrint(arena, "Bearer {s}", .{token}) catch return null;
    const user_agent = std.fmt.allocPrint(arena, "codex_cli_rs/{s} (graff)", .{version}) catch return null;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var aw: Io.Writer.Allocating = .init(arena);
    const headers = [_]std.http.Header{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "chatgpt-account-id", .value = account },
        .{ .name = "originator", .value = "codex_cli_rs" },
        .{ .name = "User-Agent", .value = user_agent },
    };
    const res = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &aw.writer,
        .extra_headers = &headers,
    }) catch return null;
    if (@backingInt(res.status) != 200) return null;
    return parseCodexSnapshot(arena, aw.writer.buffered());
}

pub fn writeCodexCache(io: Io, arena: Allocator, home: []const u8, version: []const u8, models: []const pricing.ModelInfo) bool {
    var aw: Io.Writer.Allocating = .init(arena);
    aw.writer.writeAll("{\"source\":\"chatgpt.com/backend-api/codex/models\",\"fetched_at_ms\":") catch return false;
    aw.writer.print("{d},\"client_version\":", .{util.unixMs(io)}) catch return false;
    var version_stringify: std.json.Stringify = .{ .writer = &aw.writer };
    version_stringify.write(version) catch return false;
    aw.writer.writeAll(",\"models\":[") catch return false;
    for (models, 0..) |model, i| {
        if (i > 0) aw.writer.writeByte(',') catch return false;
        aw.writer.writeAll("{\"name\":") catch return false;
        var name_stringify: std.json.Stringify = .{ .writer = &aw.writer };
        name_stringify.write(model.name) catch return false;
        aw.writer.print(",\"context\":{d}", .{model.context}) catch return false;
        if (model.default_effort) |v| aw.writer.print(",\"default_effort\":\"{s}\"", .{v}) catch return false;
        if (model.default_verbosity) |v| aw.writer.print(",\"default_verbosity\":\"{s}\"", .{v}) catch return false;
        if (model.supports_ultrafast) aw.writer.writeAll(",\"supports_ultrafast\":true") catch return false;
        aw.writer.writeByte('}') catch return false;
    }
    aw.writer.writeAll("]}\n") catch return false;
    for ([_][]const u8{ codexDirPath(arena, home), codexFlatPath(arena, home) }) |path| {
        if (path.len == 0) continue;
        credential_store.replaceFile(io, Io.Dir.cwd(), path, aw.writer.buffered(), .default_file) catch continue;
        return true;
    }
    return false;
}

/// Activate an account-scoped Codex catalog (5-minute TTL, client-version-keyed).
pub fn loadCodexCatalog(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, codex_home: []const u8, token: []const u8, account: []const u8, force_refresh: bool, allow_network: bool) void {
    // Retired (ADR 0400): `codex` aliases the ChatGPT sign-in; nothing is read or fetched here.
    if (true) return;
    // Account catalogs are meaningful only with the account that produced
    // them. Logged-out sessions use the current baked picker instead of an
    // arbitrary prior account's stale catalog.
    if (token.len == 0 or account.len == 0) {
        codex_catalog_source = "baked fallback — no Codex login";
        return;
    }
    const native_data = readSmall(io, arena, nativeCodexPath(arena, codex_home));
    const native = if (native_data) |data| parseCodexSnapshot(arena, data) else null;
    // GRAFF_CODEX_URL runs are hermetic w.r.t. the shared per-HOME cache in
    // BOTH directions: a fresh real-origin cache must not shadow the override
    // (read skip here), and an override-origin snapshot is never written back
    // (see below). The CODEX_HOME-scoped native cache stays available — the
    // caller controls that path explicitly.
    const cached_data = if (provider.g_codex_url_override != null) null else readSmall(io, arena, codexDirPath(arena, home)) orelse readSmall(io, arena, codexFlatPath(arena, home));
    const cached = if (cached_data) |data| parseCodexSnapshot(arena, data) else null;
    var version = effectiveCodexVersion(if (allow_network) installedCodexVersion(io, arena) else null, native);
    if (!allow_network) if (cached) |snapshot| {
        version = newerCodexVersion(snapshot.client_version, version);
    };
    const now = util.unixMs(io);
    if (!force_refresh) if (cached) |snapshot| {
        const age = now - snapshot.fetched_at_ms;
        if (snapshotMatchesVersion(snapshot, version) and (!allow_network or (age >= 0 and age <= codex_cache_ttl_ms))) {
            if (pricing.activateCodexModels(arena, snapshot.models))
                codex_catalog_source = if (age >= 0 and age <= codex_cache_ttl_ms) "dynamic cache" else "stale dynamic cache";
            return;
        }
    };
    if (allow_network) {
        if (fetchCodexSnapshot(io, gpa, arena, token, account, version)) |snapshot| {
            if (pricing.activateCodexModels(arena, snapshot.models)) {
                codex_catalog_source = "live account catalog";
                // Never persist an override-origin snapshot into the real cache.
                if (provider.g_codex_url_override == null) _ = writeCodexCache(io, arena, home, version, snapshot.models);
                return;
            }
        }
    }
    if (cached) |snapshot| if (snapshotMatchesVersion(snapshot, version) and pricing.activateCodexModels(arena, snapshot.models)) {
        codex_catalog_source = "stale dynamic cache (offline)";
        return;
    };
    if (native) |snapshot| if (snapshotMatchesVersion(snapshot, version) and pricing.activateCodexModels(arena, snapshot.models)) {
        codex_catalog_source = "Codex native cache (offline)";
        return;
    };
    codex_catalog_source = "baked fallback — live refresh unavailable";
}

/// GET models.dev/api.json (~3 MB) and parse it into the arena, or null on any
/// failure (offline, non-200, malformed) — the caller falls back to baked data.
fn fetchModelsDev(io: Io, gpa: Allocator, arena: Allocator) ?Value {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var aw: Io.Writer.Allocating = .init(arena);
    const extra = [_]std.http.Header{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "User-Agent", .value = "graff-models/1.0" }, // models.dev 403s a bare UA
    };
    const res = client.fetch(.{
        .location = .{ .url = models_dev_url },
        .method = .GET,
        .response_writer = &aw.writer,
        .extra_headers = &extra,
    }) catch return null;
    if (@backingInt(res.status) != 200) return null;
    const v = std.json.parseFromSliceLeaky(Value, arena, aw.writer.buffered(), .{ .allocate = .alloc_always }) catch return null;
    if (v != .object) return null;
    return v;
}

/// Extract window + costs from one models.dev model object.
fn metaOf(m: std.json.ObjectMap, name: []const u8) Meta {
    var context: u64 = 0;
    if (m.get("limit")) |lv| if (lv == .object) {
        context = u64Field(lv.object, "context");
    };
    var in: f64 = 0;
    var out: f64 = 0;
    var cache: f64 = 0;
    if (m.get("cost")) |cv| if (cv == .object) {
        in = numField(cv.object, "input") orelse 0;
        out = numField(cv.object, "output") orelse 0;
        cache = numField(cv.object, "cache_read") orelse 0;
    };
    return .{ .name = name, .context = context, .in = in, .out = out, .cache = cache };
}

/// Find `name` in a provider's models map: exact id key first, then the same
/// normalized-alias rule pricing uses (so "gpt5.6" matches "gpt-5.6").
fn matchInModels(models: std.json.ObjectMap, name: []const u8) ?Meta {
    if (models.get(name)) |mv| if (mv == .object) return metaOf(mv.object, name);
    var it = models.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .object) continue;
        if (pricing.modelAliasEquals(e.key_ptr.*, name)) return metaOf(e.value_ptr.object, name);
    }
    return null;
}

fn modelsOf(doc: std.json.ObjectMap, provider_id: []const u8) ?std.json.ObjectMap {
    const pv = doc.get(provider_id) orelse return null;
    if (pv != .object) return null;
    const mv = pv.object.get("models") orelse return null;
    if (mv != .object) return null;
    return mv.object;
}

/// Look up a graff model name across the whole models.dev doc, preferring the
/// canonical vendor providers before scanning everything else.
fn findModel(doc: std.json.ObjectMap, name: []const u8) ?Meta {
    for (canonical_providers) |pid| {
        if (modelsOf(doc, pid)) |models| if (matchInModels(models, name)) |m| return m;
    }
    var it = doc.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const models = entry.value_ptr.object.get("models") orelse continue;
        if (models != .object) continue;
        if (matchInModels(models.object, name)) |m| return m;
    }
    return null;
}

/// Serialize the refreshed rows and write them to the cache file, returning the
/// path actually written (dir form first, flat dotfile fallback), or null.
fn writeCache(io: Io, arena: Allocator, home: []const u8, metas: []const Meta) ?[]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    aw.writer.writeAll("{\"source\":\"models.dev/api.json\",\"models\":[") catch return null;
    for (metas, 0..) |m, i| {
        if (i > 0) aw.writer.writeAll(",") catch return null;
        aw.writer.print("{{\"name\":\"{s}\",\"context\":{d},\"in\":{d},\"out\":{d},\"cache\":{d}}}", .{ m.name, m.context, m.in, m.out, m.cache }) catch return null;
    }
    aw.writer.writeAll("]}\n") catch return null;
    const bytes = aw.writer.buffered();
    for ([_][]const u8{ dirPath(arena, home), flatPath(arena, home) }) |path| {
        if (path.len == 0) continue;
        credential_store.replaceFile(io, Io.Dir.cwd(), path, bytes, .default_file) catch continue;
        return path;
    }
    return null;
}

/// Read the cache bytes (dir form first, then flat), or null when neither is
/// present — the overlays stay empty and the baked table is the sole source.
fn readCache(io: Io, arena: Allocator, home: []const u8) ?[]const u8 {
    for ([_][]const u8{ dirPath(arena, home), flatPath(arena, home) }) |path| {
        if (path.len == 0) continue;
        if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024))) |data| return data else |_| {}
    }
    return null;
}

/// Populate pricing.zig's runtime overlays from the on-disk cache. Called once
/// at startup (resolveKeys) and again right after a refresh. No-op when the
/// cache is absent/unreadable/malformed, so it never blocks or fails a run.
pub fn loadOverlay(io: Io, arena: Allocator, home: []const u8) void {
    const data = readCache(io, arena, home) orelse return;
    const v = std.json.parseFromSliceLeaky(Value, arena, data, .{ .allocate = .alloc_always }) catch return;
    if (v != .object) return;
    const arr = v.object.get("models") orelse return;
    if (arr != .array) return;
    var prices: std.ArrayList(pricing.ModelPrice) = .empty;
    var ctxs: std.ArrayList(pricing.ModelInfo) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        const name = strFieldObj(item.object, "name") orelse continue;
        if (name.len == 0) continue;
        const nm = arena.dupe(u8, name) catch continue;
        const in = numField(item.object, "in") orelse 0;
        const out = numField(item.object, "out") orelse 0;
        const cache = numField(item.object, "cache") orelse 0;
        const context = u64Field(item.object, "context");
        if (in > 0 or out > 0) {
            var price = pricing.priceFor(name) orelse pricing.ModelPrice{ .name = nm, .in = 0, .out = 0, .cache = 0 };
            price.name = nm;
            price.in = in;
            price.out = out;
            price.cache = cache;
            prices.append(arena, price) catch {};
        }
        if (context > 0) ctxs.append(arena, .{ .provider = "", .name = nm, .context = context }) catch {};
    }
    if (prices.items.len > 0) pricing.price_overlay = prices.toOwnedSlice(arena) catch pricing.price_overlay;
    if (ctxs.items.len > 0) pricing.context_overlay = ctxs.toOwnedSlice(arena) catch pricing.context_overlay;
}

/// FYI after a refresh: upstream gpt-5+/claude models.dev lists that graff's
/// catalog doesn't yet, so the user can spot a new release at a glance.
fn reportNew(doc: std.json.ObjectMap, out: *Io.Writer) void {
    const checks = [_]struct { pid: []const u8, prefix: []const u8 }{
        .{ .pid = "openai", .prefix = "gpt-5" },
        .{ .pid = "openai", .prefix = "gpt-6" },
        .{ .pid = "anthropic", .prefix = "claude" },
    };
    var shown: usize = 0;
    for (checks) |c| {
        const models = modelsOf(doc, c.pid) orelse continue;
        var it = models.iterator();
        while (it.next()) |e| {
            const id = e.key_ptr.*;
            if (!std.mem.startsWith(u8, id, c.prefix)) continue;
            if (pricing.modelInTable(id)) continue;
            if (shown == 0) out.writeAll("\nupstream models.dev lists that graff's catalog doesn't yet:\n") catch {};
            if (shown < 12) out.print("  · {s} ({s})\n", .{ id, c.pid }) catch {};
            shown += 1;
        }
    }
    if (shown > 12) out.print("  … and {d} more\n", .{shown - 12}) catch {};
}

/// `graff models refresh`: Codex was force-refreshed by startup.runSubcommand;
/// now pull models.dev, cache window+price for every active model name, apply it
/// live, and report what changed / what's new.
pub fn refresh(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, out: *Io.Writer) !void {
    try out.print("fetching {s} …\n", .{models_dev_url});
    try out.flush();
    const doc = fetchModelsDev(io, gpa, arena) orelse {
        try out.writeAll("✗ could not reach models.dev (offline?) — the baked-in catalog stays in effect\n");
        try out.flush();
        return;
    };
    var metas: std.ArrayList(Meta) = .empty;
    defer metas.deinit(gpa);
    const catalog = pricing.models();
    for (catalog, 0..) |mi, i| {
        var dup = false; // dedupe: the same name can appear under several providers
        for (catalog[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, mi.name)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (findModel(doc.object, mi.name)) |meta| metas.append(gpa, meta) catch {};
    }
    const path = writeCache(io, arena, home, metas.items) orelse {
        try out.writeAll("✗ refreshed, but could not write the cache file (check ~ permissions)\n");
        try out.flush();
        return;
    };
    try out.print("✓ refreshed {d} models from models.dev → {s}\n", .{ metas.items.len, path });
    reportNew(doc.object, out);
    loadOverlay(io, arena, home); // apply to this process too
    pricing_db.ensure(io, gpa, arena, home, true); // strictly after loadOverlay: it appends, models.dev assigns
    if (pricing_db.source.len != 0) try out.print("✓ price database: {s}\n", .{pricing_db.source});
    try out.flush();
}

/// `graff models`: print the effective catalog (baked table + any refresh
/// overlay), grouped by provider, with the live window and per-1M price.
pub fn list(out: *Io.Writer) !void {
    const fresh = pricing.price_overlay.len > 0 or pricing.context_overlay.len > 0;
    const catalog = pricing.models();
    try out.print("model catalog — {d} entries{s}\n", .{ catalog.len, if (fresh) " (refreshed from models.dev)" else "" });
    var last: []const u8 = "";
    for (catalog) |m| {
        if (!std.mem.eql(u8, m.provider, last)) {
            if (std.mem.eql(u8, m.provider, "codex"))
                try out.print("\n{s} ({s}):\n", .{ m.provider, codex_catalog_source })
            else if (std.mem.eql(u8, m.provider, "kimi"))
                try out.print("\n{s} ({s}):\n", .{ m.provider, kimi_catalog.catalog_source })
            else
                try out.print("\n{s}:\n", .{m.provider});
            last = m.provider;
        }
        const ctx = pricing.contextFor(m.provider, m.name);
        if (std.mem.eql(u8, m.provider, "codex")) {
            try out.print("  {s:<34}{d:>10} ctx   (subscription)\n", .{ m.name, ctx });
        } else if (pricing.priceForProvider(m.provider, m.name)) |p| {
            try out.print("  {s:<34}{d:>10} ctx   ${d}/{d} per 1M\n", .{ m.name, ctx, p.in, p.out });
        } else {
            try out.print("  {s:<34}{d:>10} ctx   (unpriced)\n", .{ m.name, ctx });
        }
    }
    try out.writeAll("\nrefresh live catalogs:  graff refresh\n");
    try out.flush();
}

/// `graff models [refresh]` entry point (dispatched from startup.runSubcommand).
pub fn command(io: Io, gpa: Allocator, arena: Allocator, home: []const u8, sub_args: []const []const u8) !void {
    var obuf: [8 * 1024]u8 = undefined;
    var ow = Io.File.stdout().writer(io, &obuf);
    const out = &ow.interface;
    if (sub_args.len > 0 and (std.mem.eql(u8, sub_args[0], "refresh") or
        std.mem.eql(u8, sub_args[0], "--refresh") or std.mem.eql(u8, sub_args[0], "update")))
    {
        try out.print("Codex catalog: {s}\n", .{codex_catalog_source});
        try refresh(io, gpa, arena, home, out);
        return;
    }
    loadOverlay(io, arena, home); // reflect a prior refresh in the listing
    pricing_db.ensure(io, gpa, arena, home, false); // cached price sheet only; `refresh` is the online arm
    try list(out);
}

test "numField reads int and float JSON numbers; u64Field clamps" {
    try cache_tests.numberFields(numField, u64Field);
}

test "lazy Codex catalog can be invalidated after account changes" {
    try cache_tests.lazyCatalog(LazyCodexCatalog, &codex_catalog_source);
}

test "findModel prefers the canonical vendor over a reseller markup" {
    try cache_tests.canonicalVendor(findModel);
}

test "Codex snapshot uses visible remote slugs and their advertised contexts" {
    try cache_tests.visibleSnapshots(parseCodexSnapshot);
}

test "Codex discovery never regresses below Graff's supported client version" {
    try cache_tests.versionFloor(codex_client_version_floor, effectiveCodexVersion, snapshotMatchesVersion);
}
