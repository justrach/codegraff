//! Speculative background wake for dormant stdio MCP servers.
//!
//! When `mcp_preload` or `load_tool_schemas` / `mcp_select_tool` enables a
//! server's schemas, starting the child process in parallel with the model turn
//! hides cold-start spawn and handshake behind model latency.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const mcp = @import("mcp.zig");
const mcp_conn = @import("mcp_conn.zig");
const mcp_lazy = @import("mcp_lazy.zig");
const mcp_rpc = @import("mcp_rpc.zig");

/// Unit tests flip this to exercise background wake against a fixture server.
pub var allow_in_test: bool = false;

/// Queue a background wake if `server_name` is registered and still dormant.
/// Safe to call repeatedly or from any thread; never blocks on spawn/handshake.
pub fn wakeServer(reg: *mcp.Registry, server_name: []const u8) void {
    if (builtin.is_test and !allow_in_test) return;
    if (reg.retry_abort) |ev| if (ev.isSet()) return;
    const cat = reg.snapshot();
    const idx = cat.serverIndex(server_name) orelse return;
    const server = cat.servers[idx];
    if (mcp_conn.view(server).kind != .dormant) return;
    if (server.wake_queued.swap(true, .acq_rel)) return;
    const admin = reg.admin.lock(reg.io);
    defer admin.release(reg.io);
    // Never `io.async`: running inline would block the turn on server startup.
    const fut = reg.io.concurrent(wakeTask, .{ reg, server }) catch {
        server.wake_queued.store(false, .release);
        return;
    };
    reg.pending_wakes.append(reg.gpa, fut) catch {
        var cancel_fut = fut;
        cancel_fut.cancel(reg.io);
        server.wake_queued.store(false, .release);
    };
}

fn wakeTask(reg: *mcp.Registry, server: *mcp_rpc.Server) void {
    if (reg.retry_abort) |ev| if (ev.isSet()) return;
    const held = mcp_conn.lock(server, reg.io);
    defer held.release(reg.io);
    if (server.conn.retired or server.transport != .dormant) return;
    if (reg.retry_abort) |ev| if (ev.isSet()) return;
    mcp_lazy.wake(reg, server) catch {
        server.wake_queued.store(false, .release);
    };
}

/// Cancel and join every speculative wake before `Registry.deinit` tears down
/// transports or arenas so nothing outlives `reg.io`.
pub fn joinPending(reg: *mcp.Registry) void {
    var list: std.ArrayList(Io.Future(void)) = .empty;
    {
        const admin = reg.admin.lock(reg.io);
        defer admin.release(reg.io);
        list = reg.pending_wakes;
        reg.pending_wakes = .empty;
    }
    defer list.deinit(reg.gpa);
    for (list.items) |*fut| fut.cancel(reg.io);
}

test "wakeServer transitions a dormant stdio server in the background without leaks" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const prev = allow_in_test;
    allow_in_test = true;
    defer allow_in_test = prev;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var reg = mcp.Registry.empty(gpa, io);
    defer reg.deinit();
    reg.stdio_probe = false;
    var a_state = std.heap.ArenaAllocator.init(gpa);
    defer a_state.deinit();
    const a = a_state.allocator();
    const script =
        \\while read -r l; do
        \\  id=$(printf '%s' "$l" | sed -n 's/^{"jsonrpc":"2.0","id":\([0-9]*\),.*/\1/p')
        \\  [ -z "$id" ] && continue
        \\  case "$l" in
        \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"w","version":"1"}}}\n' "$id" ;;
        \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"ping","description":"d","inputSchema":{"type":"object"}}]}}\n' "$id" ;;
        \\    *) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"no"}}\n' "$id" ;;
        \\  esac
        \\done
    ;
    var cfg: std.json.ObjectMap = .empty;
    try cfg.put(a, "command", .{ .string = "/bin/sh" });
    var argv = std.json.Array.init(a);
    try argv.appendSlice(&.{ .{ .string = "-c" }, .{ .string = script } });
    try cfg.put(a, "args", .{ .array = argv });
    const server = try reg.arena().create(mcp_rpc.Server);
    server.* = .{
        .name = "sleeper",
        .transport = .{ .dormant = .{ .cfg = try mcp_lazy.cloneMap(reg.arena(), cfg) } },
        .era = .legacy,
        .protocol_version = "2025-06-18",
        .initialized = false,
    };
    try @import("mcp_registry_state.zig").append(&reg, &.{server}, &.{});
    try std.testing.expectEqual(@import("mcp_conn.zig").Kind.dormant, mcp_conn.view(server).kind);
    wakeServer(&reg, "sleeper");
    var waited: usize = 0;
    while (waited < 200 and mcp_conn.view(server).kind == .dormant) : (waited += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expectEqual(@import("mcp_conn.zig").Kind.stdio, mcp_conn.view(server).kind);
}
