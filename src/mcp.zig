//! Minimal MCP (Model Context Protocol) client over stdio and Streamable HTTP.
//!
//! A config entry — from the workspace `.mcp.json`, from the user-level
//! `~/.codegraff/mcp.json`, or from the two merged (mcp_config.zig) — may
//! contain either `command`/`args` (a child process using newline-delimited
//! JSON-RPC on stdio) or `url` (JSON-RPC POSTs using MCP's Streamable HTTP
//! transport). Both run the initialize -> initialized -> tools/list handshake
//! and expose discovered tools to the agent.
//!
//! Concurrency (ADR 0387): tool calls arrive from agent pool threads. A
//! server's transport state (stdio pipes, HTTP session IDs) is sequential, so
//! each round trip holds that server's call lock (mcp_conn.zig) and nothing
//! else; the catalog, the staged results and connect/merge bookkeeping each
//! have their own lock, and none of them is held across a call.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const mcp_config = @import("mcp_config.zig"); // #345: .mcp.json merged with the user-level ~/.codegraff/mcp.json
const mcp_boot = @import("mcp_boot.zig"); // parallel connect fan-out; Registry.init re-exports it
const mcp_http = @import("mcp_http.zig");
const mcp_protocol = @import("mcp_protocol.zig");
const mcp_stdio = @import("mcp_stdio.zig");
const mcp_teardown = @import("mcp_teardown.zig");
const shutdown_trace = @import("shutdown_trace.zig"); // #364: teardown phase stamps
const mcp_rpc = @import("mcp_rpc.zig");
const mcp_cache = @import("mcp_cache.zig");
const util = @import("util.zig");
const vision = @import("vision.zig"); // #249: MCP image results become staged vision blocks
const checked = @import("checked.zig");
const registry_state = @import("mcp_registry_state.zig");
pub const Catalog = registry_state.Catalog;

const rewriteOneOf = mcp_protocol.rewriteOneOf;
const HttpTransport = mcp_http.HttpTransport;
pub const validRemoteUrl = mcp_http.validRemoteUrl;
const Server = mcp_rpc.Server;
const Transport = mcp_rpc.Transport;
const deinitServer = mcp_rpc.deinitServer;

pub const Tool = struct {
    server_name: ?[]const u8 = null, // raw configuration identity; null for legacy fixtures
    ui_resource_uri: ?[]const u8 = null,
    server_index: usize,
    original_name: []const u8, // name as the server knows it
    qualified_name: []const u8, // "mcp__<server>__<tool>" shown to the model
    description: []const u8,
    input_schema: Value, // arena-owned parsed JSON Schema
    read_only: bool = false, // the server's `readOnlyHint` (ADR 0228)
    pub fn serverName(tool: Tool) []const u8 {
        return tool.server_name orelse @import("mcp_names.zig").serverOf(tool.qualified_name);
    }
};

pub const Registry = struct {
    gpa: Allocator,
    io: Io,
    home: []const u8,
    arena_state: std.heap.ArenaAllocator,
    /// Connect, merge and reconnect bookkeeping: `pending_starts`,
    /// `pending_names`, `first_request_join_skipped`, `connect_notices`,
    /// `task_arenas`, and `lazy_stdio` while a reconnect overrides it. Every
    /// change to the server list holds it. It may be held across a NEW
    /// server's handshake, never across a call, and whoever holds it never
    /// waits for a server's call lock (ADR 0387).
    admin: checked.Locked(void) = .init({}),
    /// Servers, tools and withdrawn tools: read with `snapshot`, written
    /// through mcp_registry_state.zig. Short sections, no I/O.
    catalog: checked.Locked(Catalog) = .init(.{}),
    /// What tool results leave for the session (staged images, the last MCP
    /// app view). Short sections, no I/O.
    results: checked.Locked(registry_state.Results) = .init(.{}),
    /// Transport failure withdrew tools; owner thread rebuilds its next catalog.
    catalog_dirty: std.atomic.Value(bool) = .init(false),
    /// Startup connection/failure lines are developer diagnostics, not normal REPL output.
    show_diagnostics: bool = false,
    /// The stdio spec's backward-compatibility SHOULD: a dual-era client
    /// probes `server/discover` before assuming legacy. ON by default;
    /// `GRAFF_MCP_PROBE=0` opts out.
    /// The cost was measured against the stdio server this repo actually
    /// ships with, timing to the "connected" line rather than to process
    /// exit: probe on and off are within run-to-run noise, because a legacy
    /// server either answers the unknown method with an error at once or
    /// closes stdout and is respawned. Only a server that SILENTLY IGNORES it
    /// pays the timeout above, and it pays it once per process.
    /// Only `Registry.init` reads the environment, so a `Registry.empty*`-
    /// constructed registry keeps this field default (true) and cannot be
    /// opted out of the probe by `GRAFF_MCP_PROBE=0` — the env var reaches
    /// only the config-file path.
    stdio_probe: bool = true,
    /// Cached stdio servers start on first use (mcp_lazy.zig). Only
    /// `Registry.init` reads `GRAFF_MCP_EAGER`; verification paths set false.
    lazy_stdio: bool = true,
    /// Resolved user-level MCP config (`~/.codegraff/mcp.json` or the
    /// `GRAFF_MCP_CONFIG` override), borrowed from the caller. Null when there
    /// is no global config. Kept on the registry because `/mcp trust` re-reads
    /// it mid-session — including on the consent-declined path, where the
    /// registry came from `empty*` and `init` never ran, so session_start sets
    /// this field either way.
    global_config_path: ?[]const u8 = null,
    /// True when `global_config_path` came from `GRAFF_MCP_CONFIG`. `/mcp trust`
    /// re-reads through the same wholesale-off rule `init` used (#549).
    global_is_override: bool = false,
    /// Per-server arenas from mcp_boot's parallel connect fan-out (each
    /// connect task allocates from its own).
    /// Freed in deinit AFTER the transports referencing them are torn down.
    task_arenas: []std.heap.ArenaAllocator = &.{},
    /// Unjoined startServer futures from a deferred --yolo boot.
    pending_starts: []mcp_boot.PendingStart = &.{},
    /// Speculative background wake futures (`mcp_wake.zig`), joined on deinit.
    pending_wakes: std.ArrayList(Io.Future(void)) = .empty,
    /// Set by `deinit` so a start pausing before its retry stops pausing
    /// (mcp_start.Ctx.abort). Heap-owned; created with the first start.
    retry_abort: ?*Io.Event = null,
    /// Names paired with `pending_starts` so companion auto-connect can skip
    /// a second spawn of a server the deferred fan-out already queued.
    pending_names: []const []const u8 = &.{},
    /// First model call already declined to wait on `pending_starts` (ADR 0035).
    first_request_join_skipped: bool = false,
    /// Background connects to report on the next root request (ADR 0230).
    connect_notices: @import("mcp_connect_notice.zig").Joined = .{},
    /// The boot prewarm's task-local registry only: each stdio child is
    /// published here so a discard can end the handshake (boot_prewarm.Watch).
    spawn_watch: ?*@import("boot_prewarm.zig").Watch = null,

    /// Thread-safe (the arena over a thread-safe gpa); frees nothing before `deinit`.
    pub fn arena(self: *Registry) Allocator {
        return self.arena_state.allocator();
    }

    /// The catalog as it is now. Its slices are never changed in place, so
    /// the copy stays consistent after the lock is let go.
    pub fn snapshot(reg: *Registry) Catalog {
        return registry_state.snapshot(reg);
    }
    /// Fixtures and private registries; live writers use mcp_registry_state.zig.
    pub const setTools = registry_state.setTools;
    pub const setServers = registry_state.setServers;
    pub const setWithdrawn = registry_state.setWithdrawn;

    /// Load the workspace `.mcp.json` merged with the user-level global config
    /// at `global_path` (see mcp_config.zig; project entries win on a name
    /// clash), where an entry holds either `command`/`args`/`env` or a
    /// Streamable HTTP `url`; handshake each server and collect their tools.
    /// Returns null (no error) when NEITHER file exists — MCP is optional.
    /// `global_path` is borrowed, not copied: it must outlive the registry,
    /// which re-reads it on `/mcp trust`.
    /// The fan-out lives in mcp_boot.zig (600-line ceiling): servers connect
    /// CONCURRENTLY and merge in config order, so startup pays the slowest
    /// handshake, not the sum of them.
    pub const init = mcp_boot.init;

    /// An empty registry (no config file present), so the harness can still
    /// accept servers added at runtime via `addServer`.
    pub fn empty(gpa: Allocator, io: Io) Registry {
        return emptyWithOAuthHome(gpa, io, "");
    }

    /// An empty registry that can load OAuth tokens rooted under `home`.
    pub fn emptyWithOAuthHome(gpa: Allocator, io: Io, home: []const u8) Registry {
        return .{ .gpa = gpa, .io = io, .home = home, .arena_state = std.heap.ArenaAllocator.init(gpa) };
    }

    /// Spawn + handshake a server at runtime and append its tools. Returns the
    /// number of tools it exposed. The servers/tools slices are rebuilt (arena);
    /// callers must re-render their tool list afterward. Run between turns only
    /// (no tool calls in flight).
    pub fn addServer(reg: *Registry, name: []const u8, command: []const u8, args: []const []const u8) !usize {
        const admin = reg.admin.lock(reg.io);
        defer admin.release(reg.io);
        const cat = reg.snapshot();
        if (cat.serverIndex(name) != null) return error.McpServerAlreadyConnected;
        const a = reg.arena();
        var servers: std.ArrayList(*Server) = .empty;
        try servers.appendSlice(a, cat.servers);
        var tools: std.ArrayList(Tool) = .empty; // the new server's only

        var cfg: std.json.ObjectMap = .empty;
        try cfg.put(a, "command", .{ .string = try a.dupe(u8, command) });
        var argv = std.json.Array.init(a);
        for (args) |arg| try argv.append(.{ .string = try a.dupe(u8, arg) });
        try cfg.put(a, "args", .{ .array = argv });

        try reg.startServer(a, &servers, &tools, try a.dupe(u8, name), cfg);
        try registry_state.append(reg, servers.items, tools.items);
        return tools.items.len;
    }

    /// Connect a Streamable HTTP server at runtime. `headers` are copied into
    /// registry storage and sent on every request (for example Authorization).
    pub fn addRemoteServer(reg: *Registry, name: []const u8, url: []const u8, headers: []const std.http.Header) !usize {
        const admin = reg.admin.lock(reg.io);
        defer admin.release(reg.io);
        const cat = reg.snapshot();
        if (cat.serverIndex(name) != null) return error.McpServerAlreadyConnected;
        const a = reg.arena();
        var servers: std.ArrayList(*Server) = .empty;
        try servers.appendSlice(a, cat.servers);
        var tools: std.ArrayList(Tool) = .empty; // the new server's only

        var cfg: std.json.ObjectMap = .empty;
        try cfg.put(a, "url", .{ .string = try a.dupe(u8, url) });
        if (headers.len > 0) {
            var header_obj: std.json.ObjectMap = .empty;
            for (headers) |header| try header_obj.put(a, try a.dupe(u8, header.name), .{ .string = try a.dupe(u8, header.value) });
            try cfg.put(a, "headers", .{ .object = header_obj });
        }

        try reg.startServer(a, &servers, &tools, try a.dupe(u8, name), cfg);
        try registry_state.append(reg, servers.items, tools.items);
        return tools.items.len;
    }

    /// Connect any configured server not already running — the in-session
    /// equivalent of having started with `--yolo`, so a user who declined the
    /// startup consent prompt can opt in later without a restart. Reads the
    /// same merged project + global set `init` does, so a `~/.codegraff/mcp.json`
    /// entry is trusted here too. Replays the `init` connect path (so
    /// per-server `env` is preserved, which `addServer` drops), skipping
    /// servers already in the registry by name (idempotent: won't double-spawn
    /// an auto-activated muonry). Returns the number of servers newly
    /// connected. Caller must re-render its tool list. Run between turns only
    /// (no tool calls in flight).
    pub fn trustWorkspace(reg: *Registry, config_path: []const u8) !usize {
        const admin = reg.admin.lock(reg.io);
        defer admin.release(reg.io);
        const a = reg.arena();
        const merged = mcp_config.load(reg.io, a, Io.Dir.cwd(), config_path, reg.global_config_path, reg.home, reg.global_is_override);

        const cat = reg.snapshot();
        var servers: std.ArrayList(*Server) = .empty;
        try servers.appendSlice(a, cat.servers);
        var tools: std.ArrayList(Tool) = .empty; // the new servers' only
        const before = servers.items.len;

        const state = @import("mcp_state.zig").load(reg.io, a, reg.home);
        var it = merged.servers.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (entry.value_ptr.* != .object or state.isDisabled(name)) continue; // switched off: graff mcp disable
            if (!state.isEnabled(name) and @import("mcp_state.zig").offInConfig(entry.value_ptr.*.object)) continue; // off in its own file
            // Already connected (auto-activated muonry, or a prior /mcp trust)? skip.
            if (cat.serverIndex(name) != null) continue;
            reg.startServer(a, &servers, &tools, try a.dupe(u8, name), entry.value_ptr.*.object) catch |err| {
                if (reg.show_diagnostics) std.debug.print("  [mcp:{s}] failed to start: {t}\n", .{ name, err });
                @import("mcp_start.zig").note(name, err); // /mcp says why
            };
        }
        try registry_state.append(reg, servers.items, tools.items);
        return servers.items.len - before;
    }

    /// Number of tools a given server (by index) contributed — for `/mcp`.
    /// Pair it with the server list of the same `snapshot` when iterating.
    pub fn toolCount(reg: *Registry, server_index: usize) usize {
        return reg.snapshot().toolCount(server_index);
    }
    /// Whether the server declared this qualified tool read-only (ADR 0228).
    pub fn declaresReadOnly(reg: *Registry, qualified: []const u8) bool {
        const tool = reg.snapshot().find(qualified) orelse return false;
        return tool.read_only;
    }

    pub fn snapshotTools(reg: *Registry, allocator: Allocator) ![]Tool {
        return allocator.dupe(Tool, reg.snapshot().tools);
    }
    /// Spawn a stdio child and wire up its transport. Factored out of
    /// `startServer` so the `GRAFF_MCP_PROBE` path can call it a second
    /// time: some legacy SDK servers close stdout on an unrecognized
    /// pre-`initialize` message (`server/discover`), and the only fix is a
    /// fresh process — the closed one can't be un-closed.
    pub fn spawnStdio(reg: *Registry, a: Allocator, argv: []const []const u8, env_map: ?*std.process.Environ.Map, cwd: ?[]const u8) !Transport {
        var child = try mcp_stdio.spawnGrouped(reg.io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .environ_map = env_map,
            .cwd = if (cwd) |path| .{ .path = path } else .inherit,
        });
        errdefer mcp_stdio.stopChild(reg.io, &child);
        const in_buf = try a.alloc(u8, 64 * 1024);
        const out_buf = try a.alloc(u8, 1 << 20);
        if (reg.spawn_watch) |w| w.publish(child.id);
        return .{ .stdio = .{
            .child = child,
            .stdin_writer = child.stdin.?.writerStreaming(reg.io, in_buf),
            .stdout_reader = child.stdout.?.readerStreaming(reg.io, out_buf),
        } };
    }

    pub fn startServer(
        reg: *Registry,
        a: Allocator,
        servers: *std.ArrayList(*Server),
        tools: *std.ArrayList(Tool),
        name: []const u8,
        cfg: std.json.ObjectMap,
    ) !void {
        if (@import("hard_policy.zig").check(reg.io, a, "mcp.use", name)) |denied| {
            if (reg.show_diagnostics) std.debug.print("  [mcp] {s}\n", .{denied});
            return error.HardPolicyDenied;
        }
        const command_v = cfg.get("command");
        const url_v = cfg.get("url");
        if ((command_v == null) == (url_v == null)) return error.BadMcpConfig;
        const mcp_lazy = @import("mcp_lazy.zig");
        const nanocua_command = @import("nanocua_turn.zig").bundledCommand(reg, a, name, cfg);
        const dormant_res: mcp_lazy.DormantLookup = if (reg.lazy_stdio) try mcp_lazy.dormantFromCacheWithEra(reg.io, a, reg.home, name, cfg) else .{};
        if (dormant_res.dormant) |d| {
            const tools_before = tools.items.len;
            errdefer tools.shrinkRetainingCapacity(tools_before);
            try @import("mcp_pages.zig").appendTools(a, tools, servers.items.len, d.server, d.tools);
            d.server.nanocua_command = nanocua_command;
            try servers.append(a, d.server);
            if (reg.show_diagnostics) std.debug.print("  [mcp:{s}] ready — {d} tool(s), starts on first use\n", .{ name, d.tools.array.items.len });
            return;
        }

        const server = try a.create(Server);
        // Hoisted out of the `else` branch below (rather than local to it)
        // so the GRAFF_MCP_PROBE respawn path -- which runs after this
        // if/else, once the era-detection dispatch below finds a closed
        // stdio child -- can spawn a fresh process with the same argv/env.
        var stdio_argv: std.ArrayList([]const u8) = .empty;
        var stdio_env_map: ?*std.process.Environ.Map = null;
        var stdio_cwd: ?[]const u8 = null;
        // Environ.Map owns its key/value copies with reg.gpa even though the
        // map struct itself is arena-backed. Spawn consumes the environment;
        // keep it through the possible probe respawn below, then release it.
        defer if (stdio_env_map) |map| map.deinit();
        if (url_v) |url| {
            if (url != .string) return error.BadMcpConfig;
            if (!validRemoteUrl(url.string)) return error.BadMcpUrl;

            var headers: std.ArrayList(std.http.Header) = .empty;
            var has_authorization = false;
            if (cfg.get("headers")) |headers_v| {
                if (headers_v != .object) return error.BadMcpConfig;
                var header_it = headers_v.object.iterator();
                while (header_it.next()) |entry| {
                    if (entry.value_ptr.* != .string) return error.BadMcpConfig;
                    if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "authorization")) has_authorization = true;
                    try headers.append(a, .{
                        .name = try a.dupe(u8, entry.key_ptr.*),
                        .value = try a.dupe(u8, entry.value_ptr.*.string),
                    });
                }
            }
            server.* = .{
                .name = name,
                .transport = .{ .http = .{
                    .url = try a.dupe(u8, url.string),
                    .client = .{ .allocator = reg.gpa, .io = reg.io },
                    .headers = try a.dupe(std.http.Header, headers.items),
                    .oauth_home = if (!has_authorization and reg.home.len != 0) try a.dupe(u8, reg.home) else null,
                } },
            };
            @import("http_warm.zig").seedClientCa(&server.transport.http.client, reg.gpa, reg.io);
        } else {
            const spec = try mcp_lazy.rawStdioSpec(reg.gpa, a, cfg);
            try stdio_argv.appendSlice(a, spec.argv);
            stdio_env_map = spec.env;
            stdio_cwd = spec.cwd;
            const transport: @import("mcp_rpc.zig").Transport = if (@import("mcp_share.zig").connectShared(reg.io, a, reg.home, cfg, stdio_argv.items, stdio_env_map, stdio_cwd)) |stream|
                .{ .socket = try @import("mcp_stream.zig").open(reg.io, a, stream) }
            else
                try spawnStdio(reg, a, stdio_argv.items, stdio_env_map, stdio_cwd);
            server.* = .{ .name = name, .transport = transport };
        }

        server.nanocua_command = nanocua_command;
        var registry_owns_server = false;
        errdefer if (!registry_owns_server) {
            if (reg.spawn_watch) |w| w.forget(); // before the child is reaped
            deinitServer(server, reg.io, .init(reg.io, mcp_teardown.teardown_grace)); // fresh window: not the exit path (#305)
        };
        const server_index = servers.items.len;
        const tools_before = tools.items.len;
        errdefer tools.shrinkRetainingCapacity(tools_before);

        // A fresh process can reuse last session's tools/list (MCP 2026-07-28
        // CacheableResult). HTTP hits skip the network; call() initializes a
        // 2025-11-25 session on first tools/call. Live stdio still handshakes.
        const cache_key = mcp_cache.keyFor(a, cfg);
        const now_ms = util.unixMs(reg.io);
        const looked: mcp_cache.Lookup = if (server.transport == .http)
            mcp_cache.lookupAnyAgeWithEra(reg.io, a, reg.home, cache_key)
        else if (dormant_res.looked_up)
            .{ .era = dormant_res.era }
        else
            mcp_cache.lookup(reg.io, a, reg.home, cache_key, now_ms);
        const era_hint = looked.era;
        var listed_result: ?Value = null;
        const tools_v: Value = if (looked.hit) |hit| blk: {
            server.era = hit.era;
            server.protocol_version = try a.dupe(u8, hit.protocol_version);
            // HTTP: advertise the cached catalog and let call() initialize.
            // stdio legacy: the child is already live, so complete the session.
            if (mcp_cache.handshakeOnCacheHit(hit.era, server.transport == .http)) {
                try mcp_rpc.initializeServer(server, a, a, reg.io);
            } else {
                server.initialized = hit.era == .modern;
            }
            break :blk hit.tools;
        } else blk: {
            const listed = switch (server.transport) {
                .dormant => unreachable, // only built above, from a cache hit
                .http => try mcp_rpc.connectHttp(server, a, a, era_hint),
                .stdio, .socket => stdio_listed: {
                    if (!reg.stdio_probe or era_hint == .legacy) break :stdio_listed try mcp_rpc.connectStdio(server, a, a, reg.io);
                    switch (try mcp_rpc.probeStdioResilient(server, a, reg.io)) {
                        .modern => break :stdio_listed try mcp_rpc.finishModernStdio(server, a, a, reg.io),
                        .legacy => |reason| {
                            server.probe_fallback = reason;
                            break :stdio_listed try mcp_rpc.connectStdio(server, a, a, reg.io);
                        },
                        .closed => {
                            server.probe_fallback = .server_exited;
                            if (server.transport == .socket) {
                                @import("mcp_stream.zig").close(reg.io, &server.transport.socket);
                            } else {
                                if (reg.spawn_watch) |w| w.forget(); // before the child is reaped
                                mcp_stdio.stopChild(reg.io, &server.transport.stdio.child);
                            }
                            server.transport = try spawnStdio(reg, a, stdio_argv.items, stdio_env_map, stdio_cwd);
                            break :stdio_listed try mcp_rpc.connectStdio(server, a, a, reg.io);
                        },
                    }
                },
            };
            const result_v = listed.object.get("result") orelse return error.BadMcpResponse;
            // Every page of a paginated catalog, not only the first.
            const all = try @import("mcp_pages.zig").complete(server, a, reg.io, result_v);
            listed_result = all.result;
            break :blk all.tools;
        };
        try @import("mcp_pages.zig").appendTools(a, tools, server_index, server, tools_v);
        if (@import("mcp_stream.zig").isLocal(server.transport)) @import("mcp_stream.zig").setRelaunch(&server.transport, .{ .cfg = try mcp_lazy.cloneMap(a, cfg) }); // ADR 0270
        mcp_rpc.bindNotes(server);
        @import("mcp_pages.zig").listen(server, a); // modern stdio: ask for tools/list_changed
        try servers.append(a, server);
        registry_owns_server = true;
        if (listed_result) |rv| mcp_cache.store(reg.io, a, reg.home, cache_key, server.era, server.protocol_version, rv, now_ms);
        const probe_note = if (server.probe_fallback) |reason| reason.note() else ""; // #327: a downgrade is never silent
        if (reg.show_diagnostics) std.debug.print("  [mcp:{s}] connected (mcp {s}) — {d} tool(s){s}\n", .{ name, server.protocol_version, tools_v.array.items.len, probe_note });
    }

    /// One shared window bounds the whole teardown: the loop is sequential, so
    /// a per-server grace cost N graces for N stalled peers (#305).
    /// Registry teardown for the EXIT path. If any transport was abandoned, a
    /// detached thread still holds this Io, so leave immediately rather than let
    /// a later defer tear that Io down underneath it (#325). Kept separate from
    /// `deinit` because tests and mid-session callers must never exit.
    pub fn deinitAtExit(reg: *Registry) void {
        shutdown_trace.mark("mcp-teardown"); // #364
        _ = @import("boot_prewarm.zig").stopAtExit(reg.io); // a companion prewarm nobody adopted, or one an over-budget join handed this registry (ADR 0339)
        @import("plan_scratch.zig").cleanupThis(reg.io);
        reg.deinit();
        mcp_teardown.exitIfAbandoned();
    }

    pub fn deinit(reg: *Registry) void {
        if (reg.retry_abort) |event| event.set(reg.io); // exit does not wait out a retry pause
        _ = mcp_boot.joinPending(reg);
        @import("mcp_wake.zig").joinPending(reg);
        if (reg.retry_abort) |event| reg.gpa.destroy(event);
        reg.retry_abort = null;
        const budget: mcp_teardown.Budget = .init(reg.io, mcp_teardown.teardown_grace);
        for (reg.snapshot().servers) |server| deinitServer(server, reg.io, budget);
        for (reg.task_arenas) |*ta| ta.deinit();
        reg.arena_state.deinit();
    }

    pub fn isMcp(name: []const u8) bool {
        return std.mem.startsWith(u8, name, "mcp__");
    }

    /// A call holds only its server's call lock for the round trip (ADR 0387).
    pub fn call(reg: *Registry, out_alloc: Allocator, qualified: []const u8, input: Value) !@import("mcp_call.zig").CallResult {
        return reg.callAt(out_alloc, qualified, input, @import("image_inbox.zig").unsequenced, null);
    }

    /// `call` from position `seq` of a tool batch: an image the result
    /// carries is delivered in that call's place (#1866).
    pub fn callAt(reg: *Registry, out_alloc: Allocator, qualified: []const u8, input: Value, seq: u32, turn: ?*@import("nanocua_turn.zig").Turn) !@import("mcp_call.zig").CallResult {
        return reg.callAtFor(out_alloc, qualified, input, seq, turn, null, null);
    }

    /// Per-agent variant of `callAt` (#2019): MCP image blocks go to `sink`
    /// at `seq`, judged by `supports_vision`, and the shared staged results
    /// are left alone. Holds only the target server's call lock (ADR 0387).
    pub fn callAtFor(reg: *Registry, out_alloc: Allocator, qualified: []const u8, input: Value, seq: u32, turn: ?*@import("nanocua_turn.zig").Turn, sink: ?*@import("image_inbox.zig").Sink, supports_vision: ?bool) !@import("mcp_call.zig").CallResult {
        return @import("mcp_call.zig").callFor(reg, out_alloc, qualified, input, turn, .{ .seq = seq, .sink = sink, .supports_vision = supports_vision });
    }
};

test {
    _ = @import("mcp_restart.zig"); // ADR 0270
    _ = @import("mcp_cache.zig");
    _ = @import("mcp_boot.zig");
    _ = @import("mcp_elicitation.zig");
    _ = @import("mcp_start.zig");
    _ = @import("mcp_state.zig");
    _ = @import("mcp_status.zig");
    _ = @import("mcp_status_cli.zig");
    _ = @import("mcp_reconnect.zig");
    _ = @import("mcp_listing.zig");
    _ = @import("mcp_failures.zig");
    _ = @import("mcp_list_json.zig");
    _ = @import("mcp_conn.zig");
    _ = @import("mcp_concurrency_tests.zig"); // ADR 0387
    _ = @import("mcp_lock_tests.zig");
}
