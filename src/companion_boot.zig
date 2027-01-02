//! Companion auto-connect (codedb-pro / muonry), split out of session_start
//! so the TUI boot path can name the hang and stay under 600 lines.
//!
//! An interactive session used to call `Registry.addServer` on the main
//! thread after the plugin receipt. The registry is still empty on a deferred
//! MCP boot (ADR 0035, 0230), so a PATH-installed companion looked "not
//! connected" and the handshake (stdio probe + 15s cap) sat in front of the
//! first paint. Queue it onto `pending_starts` instead; native tools run now.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const args = @import("args.zig");
const boot_prewarm = @import("boot_prewarm.zig");
const engine_events = @import("engine_events.zig");
const engine_sink = @import("engine_sink.zig");
const mcp = @import("mcp.zig");
const mcp_boot = @import("mcp_boot.zig");
const mcp_schema_gate = @import("mcp_schema_gate.zig");
const skills = @import("skills.zig");

/// Same gate as MCP `defer_join` (ADR 0230): every interactive session,
/// including ACP, not CLI `--json` / `-p`.
pub fn deferCompanion(flags: args.Flags, json_mode: bool) bool {
    return flags.oneshot_prompt == null and mcp_boot.deferMcpJoin(json_mode, mcp_boot.isAcp(flags.positionals.items));
}

pub fn probeLicensed(gpa: Allocator, io: Io) bool {
    return skills.probeCodedbproLicensed(gpa, io);
}

/// A licensed codedb-pro still pins these tools eager (search/batch extras;
/// ADR 0040: not the default reader). Skipping that pin costs a measured
/// ~2 load_tool_schemas discovery turns per task that does need pro search.
pub fn pinCompanionEager(arena: Allocator) void {
    if (mcp_schema_gate.pinnedEager("codedbpro")) return;
    const gate = &mcp_schema_gate.g_policy;
    const eager = arena.alloc([]const u8, gate.eager.len + 1) catch return;
    @memcpy(eager[0..gate.eager.len], gate.eager);
    eager[gate.eager.len] = "codedbpro";
    gate.eager = eager;
}

pub fn probeLicensedPinningEager(gpa: Allocator, io: Io, arena: Allocator) bool {
    const licensed = probeLicensed(gpa, io);
    if (licensed) pinCompanionEager(arena);
    return licensed;
}

fn dimNotice(text: []const u8) engine_events.EngineEvent {
    return .{ .session_notice = .{ .text = text, .tone = .dim } };
}

fn interactive(flags: args.Flags, json_mode: bool) bool {
    return !json_mode and flags.oneshot_prompt == null;
}

/// The notice lands on stderr. The sink branch needs `GRAFF_REPL_DEBUG` and an
/// interactive session, and every interactive session is `background`
/// (`deferCompanion`), so the callers that reach the lines below — `-p` and
/// `--json` — have `speak` false and a stdout that is the answer. stderr is
/// free, and a companion that missed the budget or failed must not be
/// indistinguishable from one that connected (ADR 0339).
fn notice(io: Io, speak: bool, sink: anytype, arena: Allocator, comptime fmt: []const u8, params: anytype) !void {
    const text = try std.fmt.allocPrint(arena, fmt, params);
    if (speak) sink.emit(io, dimNotice(text)) else std.debug.print("{s}\n", .{text});
}

/// Connect a companion under `budget_ms`, adopting a matching prewarm when one
/// exists and starting a bounded worker with resolved registry settings when
/// speculative prewarm was skipped or discarded on mismatch (#2062).
pub fn connectBounded(io: Io, registry: *mcp.Registry, name: []const u8, command: []const u8, argv: []const []const u8, budget_ms: u32) !boot_prewarm.Adopted {
    if (boot_prewarm.take(registry, name)) |joined| return joined;
    boot_prewarm.startWithin(io, registry.gpa, .{
        .name = name,
        .command = command,
        .args = argv,
        .home = registry.home,
        .stdio_probe = registry.stdio_probe,
        .lazy_stdio = registry.lazy_stdio,
        .show_diagnostics = registry.show_diagnostics,
    }, budget_ms);
    if (boot_prewarm.take(registry, name)) |joined| return joined;
    _ = try registry.addServer(name, command, argv);
    return .connected;
}

/// Spawn the first PATH-installed companion that is not already connected
/// or queued. An interactive session queues a background handshake (ADR 0230);
/// synchronous one-shot / `--json` paths connect under the boot budget.
pub fn connectCompanion(io: Io, arena: Allocator, registry: *mcp.Registry, flags: args.Flags, out: *Io.Writer, json_mode: bool, environ_map: anytype) !void {
    const sink = engine_sink.writerSink(out);
    const speak = interactive(flags, json_mode) and environ_map.get("GRAFF_REPL_DEBUG") != null;
    const background = deferCompanion(flags, json_mode);
    defer boot_prewarm.discard(io); // a prewarm this call did not adopt is stopped here
    connect: {
        for (skills.companion_servers) |c| {
            if (mcp_boot.alreadyStarting(registry, c.server)) break :connect;
            if (skills.mcpServerConnected(registry.snapshot().tools, c.server)) break :connect;
        }
        for (skills.companion_servers) |c| {
            if (skills.companionDisabled(c.server) or !skills.binOnPath(io, c.bin)) continue;
            if (background) {
                if (speak) sink.emit(io, dimNotice(try std.fmt.allocPrint(arena, "companion: {s} (background)", .{c.bin})));
                mcp_boot.queueStdio(registry, c.server, c.bin, &.{"--mcp"});
                break;
            }
            if (speak) sink.emit(io, dimNotice(try std.fmt.allocPrint(arena, "companion: connecting {s}...", .{c.bin})));
            // Project configuration, -w, registry overrides and non-interactive
            // `--json` can rule out speculative startup, not the deadline on the
            // actual handshake (#2062).
            if (connectBounded(io, registry, c.server, c.bin, &.{"--mcp"}, boot_prewarm.budgetMs(environ_map))) |adopted| {
                // `.late`: over the boot budget, so this is a hand-off and
                // not a catalog. Never let it pass as a connect — say it, on
                // `-p` too, where nothing else would (ADR 0339).
                if (adopted == .late) try notice(io, speak, &sink, arena, "companion: {s} still connecting after the boot budget — its tools appear when it lands", .{c.bin});
                break;
            } else |err| {
                try notice(io, speak, &sink, arena, "[mcp:{s}] auto-connect failed ({t}) — native tools only", .{ c.server, err });
            }
        }
    }
}

test "deferCompanion: every interactive session, not -p or --json (ADR 0230)" {
    try std.testing.expect(deferCompanion(.{ .yolo_flag = true }, false));
    try std.testing.expect(deferCompanion(.{}, false)); // interactive without --yolo
    try std.testing.expect(!deferCompanion(.{ .yolo_flag = true }, true));
    try std.testing.expect(!deferCompanion(.{ .yolo_flag = true, .oneshot_prompt = "hi" }, false));
    try std.testing.expect(!deferCompanion(.{ .oneshot_prompt = "hi" }, false));
}

test "a licensed companion is pinned eager, once, so no discovery round-trip is needed" {
    const saved = mcp_schema_gate.g_policy;
    defer mcp_schema_gate.g_policy = saved;
    mcp_schema_gate.g_policy = .{};
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(!mcp_schema_gate.pinnedEager("codedbpro"));
    pinCompanionEager(arena);
    try std.testing.expect(mcp_schema_gate.pinnedEager("codedbpro"));
    pinCompanionEager(arena);
    try std.testing.expectEqual(@as(usize, 1), mcp_schema_gate.g_policy.eager.len);
}

test "ACP companion startup stays deferred despite JSON stdout discipline" {
    const positionals = [_][]const u8{"acp"};
    const flags: args.Flags = .{ .yolo_flag = true, .positionals = .fromOwnedSlice(@constCast(&positionals)) };
    try std.testing.expect(deferCompanion(flags, true));
}
