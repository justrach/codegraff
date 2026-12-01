//! ACP v1 `session/list` (ADR 0382) for the live CLI: the saves that
//! `session/load` and `session/resume` can reopen from a workspace, newest
//! first, read from each save's header (the `/sessions` index), never its
//! messages. A save that records another workspace is left out, because load
//! refuses it there. The cursor is an opaque offset into that order.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const proto = @import("acp_protocol.zig");
const session_index = @import("session_index.zig");
const SessionEntry = session_index.SessionEntry;

pub const page_size: usize = 100;

fn invalid(w: *Io.Writer, req: proto.Request, message: []const u8) !bool {
    if (req.id != null) try proto.writeError(w, req.id, proto.err_invalid_params, message);
    return true;
}

/// True when `req` was session/list (answered here either way).
pub fn handle(io: Io, arena: Allocator, w: *Io.Writer, req: proto.Request) !bool {
    if (!std.mem.eql(u8, req.method, "session/list")) return false;
    if (req.id == null) return true;
    var params: ?std.json.ObjectMap = null;
    if (req.params) |p| switch (p) {
        .object => |o| params = o,
        .null => {},
        else => return invalid(w, req, "Invalid session/list parameters"),
    };
    var cwd: ?[]const u8 = null;
    var offset: usize = 0;
    if (params) |o| {
        if (o.get("cwd")) |v| switch (v) {
            .null => {},
            .string => |s| cwd = s,
            else => return invalid(w, req, "Invalid session/list cwd"),
        };
        if (o.get("cursor")) |v| switch (v) {
            .null => {},
            .string => |s| offset = std.fmt.parseInt(usize, s, 10) catch return invalid(w, req, "Invalid session/list cursor"),
            else => return invalid(w, req, "Invalid session/list cursor"),
        };
    }
    if (cwd) |c| if (!std.fs.path.isAbsolute(c)) return invalid(w, req, "session/list cwd must be an absolute path");
    const root = cwd orelse @import("workspace_switch.zig").currentAbs(io, arena);
    try proto.writeResult(w, req.id, try list(io, arena, root, offset, page_size));
    return true;
}

fn canonical(io: Io, arena: Allocator, path: []const u8) []const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch path;
}

fn newerFirst(_: void, a: SessionEntry, b: SessionEntry) bool {
    return a.updated_ms > b.updated_ms;
}

/// One page of `ListSessionsResponse` for the saves under `root`.
pub fn list(io: Io, arena: Allocator, root: []const u8, offset: usize, limit: usize) !Value {
    const here = canonical(io, arena, root);
    var found: std.ArrayList(SessionEntry) = .empty;
    session_index.appendWorkspaceSessions(io, arena, &found, root, true);
    var keep: std.ArrayList(SessionEntry) = .empty;
    for (found.items) |entry| {
        if (!session_index.validSessionName(entry.base)) continue;
        // A save without a recorded workspace defaults to `root` (listFromDir).
        if (!session_index.sameWorkspace(canonical(io, arena, entry.workspace), here)) continue;
        try keep.append(arena, entry);
    }
    @import("stable_sort.zig").sort(SessionEntry, keep.items, {}, newerFirst);
    var sessions = std.json.Array.init(arena);
    const start = @min(offset, keep.items.len);
    const end = @min(start + limit, keep.items.len);
    for (keep.items[start..end]) |entry| {
        var info: std.json.ObjectMap = .empty;
        try info.put(arena, "sessionId", .{ .string = entry.base });
        try info.put(arena, "cwd", .{ .string = here });
        if (entry.title) |title| try info.put(arena, "title", .{ .string = title });
        if (entry.updated_ms > 0) {
            const buf = try arena.create([24]u8);
            try info.put(arena, "updatedAt", .{ .string = @import("oauth_helpers.zig").rfc3339Utc(buf, entry.updated_ms) });
        }
        if (entry.parent) |parent| {
            var meta: std.json.ObjectMap = .empty;
            try meta.put(arena, "graff/parent", .{ .string = parent });
            try info.put(arena, "_meta", .{ .object = meta });
        }
        try sessions.append(.{ .object = info });
    }
    var result: std.json.ObjectMap = .empty;
    try result.put(arena, "sessions", .{ .array = sessions });
    if (end < keep.items.len) try result.put(arena, "nextCursor", .{ .string = try std.fmt.allocPrint(arena, "{d}", .{end}) });
    return .{ .object = result };
}

test "session/list: newest first, this workspace only, paged by an opaque cursor" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, session_index.sessions_dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    const here = try std.json.Stringify.valueAlloc(a, root, .{});
    const files = [_][2][]const u8{
        .{ "alpha", try std.fmt.allocPrint(a, "{{\"title\":\"Alpha\",\"parent\":\"base\",\"updated_ms\":1700000000000,\"workspace\":{s},\"messages\":[]}}", .{here}) },
        .{ "beta", "{\"updated_ms\":1800000000000,\"messages\":[]}" },
        .{ "moved", "{\"updated_ms\":1900000000000,\"workspace\":\"/somewhere/else\",\"messages\":[]}" },
    };
    for (files) |f| try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ session_index.sessions_dir, f[0], session_index.session_ext }), .data = f[1] });
    try tmp.dir.writeFile(io, .{ .sub_path = session_index.sessions_dir ++ "/notes.txt", .data = "x" });

    const first = (try list(io, a, root, 0, 1)).object;
    const page = first.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), page.len);
    try std.testing.expectEqualStrings("beta", page[0].object.get("sessionId").?.string);
    try std.testing.expectEqualStrings(root, page[0].object.get("cwd").?.string);
    try std.testing.expectEqualStrings("2027-01-15T08:00:00Z", page[0].object.get("updatedAt").?.string);
    try std.testing.expect(page[0].object.get("title") == null);
    const cursor = first.get("nextCursor").?.string;

    const second = (try list(io, a, root, try std.fmt.parseInt(usize, cursor, 10), 1)).object;
    const rest = second.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rest.len);
    try std.testing.expectEqualStrings("alpha", rest[0].object.get("sessionId").?.string);
    try std.testing.expectEqualStrings("Alpha", rest[0].object.get("title").?.string);
    try std.testing.expectEqualStrings("base", rest[0].object.get("_meta").?.object.get("graff/parent").?.string);
    try std.testing.expect(second.get("nextCursor") == null);

    var out: Io.Writer.Allocating = .init(a);
    const bad = proto.parseRequest(a, "{\"id\":4,\"method\":\"session/list\",\"params\":{\"cursor\":\"nope\"}}").?;
    try std.testing.expect(try handle(io, a, &out.writer, bad));
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "-32602") != null);
    const relative = proto.parseRequest(a, "{\"id\":5,\"method\":\"session/list\",\"params\":{\"cwd\":\"rel/dir\"}}").?;
    try std.testing.expect(try handle(io, a, &out.writer, relative));
    try std.testing.expect(!try handle(io, a, &out.writer, proto.parseRequest(a, "{\"id\":6,\"method\":\"session/load\"}").?));
}
