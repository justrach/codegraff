//! Local peer inspection. Legacy peer messaging was removed; use --agent-board.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const proto = @import("acp_protocol.zig");
const presence = @import("presence.zig");
const proc = @import("proc_identity.zig");
const lease = @import("worktree_lease.zig");

fn field(params: ?std.json.Value, key: []const u8) []const u8 {
    const p = params orelse return "";
    if (p != .object) return "";
    const v = p.object.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

pub fn verified(owner: lease.Owner, probe: proc.Probe) bool {
    return owner.start_id != 0 and switch (probe) {
        .id => |id| id == owner.start_id,
        else => false,
    };
}

pub fn handle(a: A, io: Io, home: []const u8, out: *Io.Writer, req: proto.Request) !bool {
    if (!std.mem.eql(u8, req.method, "graff/agents")) return false;
    if (req.id == null) return true;
    const action = field(req.params, "action");
    if (std.mem.eql(u8, action, "steer") and field(req.params, "target").len == 0) {
        const child = blk: {
            const c = field(req.params, "child");
            if (c.len > 0) break :blk c;
            const id_field = field(req.params, "id");
            if (id_field.len > 0) break :blk id_field;
            break :blk field(req.params, "subagentId");
        };
        const text = blk: {
            const t = field(req.params, "text");
            break :blk if (t.len > 0) t else field(req.params, "message");
        };
        const res = @import("subagent_steer.zig").steerRegistry(&@import("subagent.zig").g_agent_jobs, io, child, text);
        switch (res.outcome) {
            .queued => try proto.writeResult(out, req.id, .{ .status = "queued", .delivery = "queued", .id = res.id, .subagentId = res.subId(), .label = res.label() }),
            .finished => try proto.writeError(out, req.id, -32001, "Sub-agent has already finished"),
            .not_found => try proto.writeError(out, req.id, -32602, "No matching live sub-agent"),
            .invalid, .resumed => try proto.writeError(out, req.id, -32602, res.detail),
        }
        return true;
    }
    if (std.mem.eql(u8, action, "send")) {
        try proto.writeError(out, req.id, -32601, "Legacy peer messaging was removed; use --agent-board");
        return true;
    }
    const root = lease.currentIdentity(a, io, a).id;
    const dir_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ home, presence.registry_subdir });
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch {
        if (action.len != 0 and !std.mem.eql(u8, action, "list"))
            try proto.writeError(out, req.id, -32001, "Peer registry unavailable; start a Graff session first")
        else
            try proto.writeResult(out, req.id, .{ .agents = &.{}, .messages = &.{}, .delivery = "No connected Graffs" });
        return true;
    };
    defer dir.close(io);
    const all = presence.listPeersBounded(io, a, dir, 128);
    if (std.mem.eql(u8, action, "children") or std.mem.eql(u8, action, "activity") or std.mem.eql(u8, action, "cancel") or std.mem.eql(u8, action, "steer")) {
        const target = field(req.params, "target");
        const start = std.fmt.parseInt(u64, field(req.params, "startId"), 10) catch 0;
        const device = std.mem.eql(u8, field(req.params, "scope"), "device");
        for (all.records, all.probes) |owner, probe| {
            if (!verified(owner, probe) or owner.start_id != start or !std.mem.eql(u8, target, owner.session_id)) continue;
            if (!device and !std.mem.eql(u8, root, owner.identity)) continue;
            const needs_child = std.mem.eql(u8, action, "activity") or std.mem.eql(u8, action, "cancel") or std.mem.eql(u8, action, "steer");
            const child = if (needs_child) field(req.params, "child") else "";
            if (needs_child and child.len == 0) break;
            try @import("acp_agent_activity.zig").handle(a, io, dir, out, req, owner.pid, owner.start_id, child);
            return true;
        }
        try proto.writeError(out, req.id, -32602, "Parent session changed or is unavailable; refresh and select it again");
        return true;
    }
    if (action.len != 0 and !std.mem.eql(u8, action, "list")) {
        try proto.writeError(out, req.id, -32602, "Unknown agents action");
        return true;
    }
    const device = std.mem.eql(u8, field(req.params, "scope"), "device");
    const Row = struct { session: []const u8, startId: []const u8, pid: i32, title: []const u8, task: []const u8, workspace: []const u8, status: []const u8 };
    var rows: std.ArrayList(Row) = .empty;
    for (all.records, all.probes) |owner, probe| {
        if (!verified(owner, probe) or (!device and !std.mem.eql(u8, root, owner.identity))) continue;
        try rows.append(a, .{ .session = owner.session_id, .startId = try std.fmt.allocPrint(a, "{d}", .{owner.start_id}), .pid = owner.pid, .title = owner.title, .task = owner.goal, .workspace = owner.identity, .status = owner.activity });
    }
    if (std.mem.eql(u8, field(req.params, "history"), "off")) {
        try proto.writeResult(out, req.id, .{ .agents = rows.items });
        return true;
    }
    try proto.writeResult(out, req.id, .{ .agents = rows.items, .messages = &.{}, .delivery = "Legacy peer messaging was removed; enable --agent-board for shared threads." });
    return true;
}

/// Dedicated observer: no model, credentials, MCP, session files or presence entry.
pub fn run(init: std.process.Init) !void {
    var input_buf: [65536]u8 = undefined;
    var output_buf: [4096]u8 = undefined;
    var input = Io.File.stdin().reader(init.io, &input_buf);
    var output = Io.File.stdout().writer(init.io, &output_buf);
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    while (try input.interface.takeDelimiter('\n')) |line| {
        defer @import("agent_request_scratch.zig").reset(&arena);
        const req = proto.parseRequest(arena.allocator(), line);
        if (req) |r| {
            if (!try handle(arena.allocator(), init.io, init.environ_map.get("HOME") orelse "", &output.interface, r))
                try proto.writeError(&output.interface, r.id, -32601, "Observer supports graff/agents only");
        }
        try output.interface.flush();
    }
}

test "agent inspection rejects recycled and unverifiable processes" {
    try std.testing.expect(verified(.{ .start_id = 4 }, .{ .id = 4 }));
    try std.testing.expect(!verified(.{ .start_id = 4 }, .{ .id = 5 }));
    try std.testing.expect(!verified(.{ .start_id = 4 }, .unknown));
    try std.testing.expect(!verified(.{}, .{ .id = 4 }));
}

test "explicit GUI peer send reports legacy peer messaging removed" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var storage: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&storage);
    const req = proto.parseRequest(a, "{\"id\":1,\"method\":\"graff/agents\",\"params\":{\"action\":\"send\",\"target\":\"test-peer\",\"startId\":\"0\",\"text\":\"review please\",\"kind\":\"handoff\"}}\n").?;
    try std.testing.expect(try handle(a, io, "", &writer, req));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "-32601") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "--agent-board") != null);
}
