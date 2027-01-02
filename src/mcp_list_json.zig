//! `graff mcp list --json`: the merged MCP set as data, for clients (Harness's
//! MCP settings) that show and edit what graff will connect. Each server says
//! where it comes from (`project`, `global`, or `imported` from another tool's
//! config) and whether an off-list switched it off. Env and header VALUES are
//! never printed, only their names: they are often tokens.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const mcp_config = @import("mcp_config.zig");
const mcp_state = @import("mcp_state.zig");

const Server = struct {
    name: []const u8,
    source: mcp_config.Merged.Source,
    enabled: bool,
    command: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    url: ?[]const u8 = null,
    envKeys: []const []const u8 = &.{},
    headerKeys: []const []const u8 = &.{},
};

fn keysOf(arena: Allocator, cfg: std.json.ObjectMap, field: []const u8) []const []const u8 {
    const obj = cfg.get(field) orelse return &.{};
    if (obj != .object) return &.{};
    return arena.dupe([]const u8, obj.object.keys()) catch &.{};
}

fn server(arena: Allocator, merged: mcp_config.Merged, name: []const u8, cfg: Value, enabled: bool) Server {
    var out: Server = .{ .name = name, .source = merged.source(name), .enabled = enabled };
    if (cfg != .object) return out;
    const o = cfg.object;
    if (o.get("command")) |c| if (c == .string) {
        out.command = c.string;
    };
    if (o.get("url")) |u| if (u == .string) {
        out.url = u.string;
    };
    if (o.get("args")) |a| if (a == .array) {
        var args: std.ArrayList([]const u8) = .empty;
        for (a.array.items) |item| if (item == .string) args.append(arena, item.string) catch {};
        out.args = args.items;
    };
    out.envKeys = keysOf(arena, o, "env");
    out.headerKeys = keysOf(arena, o, "headers");
    return out;
}

pub fn write(io: Io, arena: Allocator, home: []const u8, merged: mcp_config.Merged, project_path: []const u8, global_path: ?[]const u8, environ_map: anytype, w: *Io.Writer) !void {
    const state = mcp_state.load(io, arena, home);
    var servers: std.ArrayList(Server) = .empty;
    var it = merged.servers.iterator();
    while (it.next()) |e| {
        const cfg_obj = if (e.value_ptr.* == .object) e.value_ptr.*.object else null;
        const skip = mcp_state.skipReason(state, e.key_ptr.*, cfg_obj, environ_map, merged.isGlobalOnly(e.key_ptr.*));
        try servers.append(arena, server(arena, merged, e.key_ptr.*, e.value_ptr.*, skip == .none));
    }
    var off = merged.disabled.iterator();
    while (off.next()) |e| try servers.append(arena, server(arena, merged, e.key_ptr.*, e.value_ptr.*, false));
    var s: std.json.Stringify = .{ .writer = w };
    try s.write(.{
        .globalPath = global_path,
        .projectPath = project_path,
        .invalidGlobal = merged.invalid_global,
        .invalidProject = merged.invalid_project,
        .servers = servers.items,
    });
    try w.writeByte('\n');
}

/// Format plain-text `graff mcp list` lines using the same boot-eligibility rule
/// as `mcp_status.offline` and `write` (#2064).
pub fn writeText(io: Io, arena: Allocator, home: []const u8, merged: mcp_config.Merged, project_path: []const u8, global_path: ?[]const u8, environ_map: anytype, w: *Io.Writer) !void {
    try mcp_config.reportInvalid(merged, w, project_path, global_path, "", "");
    const total = merged.servers.count() + merged.disabled.count();
    if (total == 0) {
        try w.writeAll("no MCP servers configured. Add one with `graff mcp add <name> -- <command> [args...]`,\nor list servers for every project in ~/" ++ mcp_config.global_rel_path ++ ".\n");
        return;
    }
    const state = mcp_state.load(io, arena, home);
    try w.print("{d} MCP server(s):\n", .{total});
    var it = merged.servers.iterator();
    while (it.next()) |entry| {
        const cfg = entry.value_ptr.*;
        if (cfg != .object) continue;
        const skip = mcp_state.skipReason(state, entry.key_ptr.*, cfg.object, environ_map, merged.isGlobalOnly(entry.key_ptr.*));
        try writeTextEntry(w, entry.key_ptr.*, cfg.object, merged.isGlobalOnly(entry.key_ptr.*), skip);
    }
    var off = merged.disabled.iterator();
    while (off.next()) |entry| {
        const cfg = entry.value_ptr.*;
        if (cfg != .object) continue;
        try writeTextEntry(w, entry.key_ptr.*, cfg.object, merged.source(entry.key_ptr.*) == .global, .off);
    }
}

fn writeTextEntry(w: *Io.Writer, name: []const u8, cfg: std.json.ObjectMap, is_global: bool, skip: mcp_state.Skip) !void {
    if (cfg.get("url")) |url| {
        try w.print("  {s}: {s}", .{ name, if (url == .string) url.string else "?" });
    } else {
        const command = if (cfg.get("command")) |c| if (c == .string) c.string else "?" else "?";
        try w.print("  {s}: {s}", .{ name, command });
        if (cfg.get("args")) |argv| if (argv == .array) for (argv.array.items) |arg| {
            if (arg == .string) try w.print(" {s}", .{arg.string});
        };
    }
    // Only what the project does not define is tagged: an entry the
    // workspace overrides is the workspace's, not the user's.
    if (is_global) try w.writeAll("  (global)");
    switch (skip) {
        .none => {},
        .off => try w.writeAll("  (off)"),
        .opt_in => try w.writeAll("  (off, optional)"),
    }
    try w.writeByte('\n');
}

test "the JSON listing tags sources, carries off-listed servers, and never prints values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "global.json", .data =
        \\{"mcpServers":{"docs":{"url":"https://g/mcp","headers":{"Authorization":"Bearer secret"}}},
        \\ "disabledMcpServers":{"parked":{"command":"/bin/parked","args":["-v"],"env":{"TOKEN":"hidden"}}}}
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".mcp.json", .data =
        \\{"mcpServers":{"local":{"command":"./srv","args":["--root","."]}}}
    });
    const NoEnv = struct {
        pub fn get(_: @This(), _: []const u8) ?[]const u8 {
            return null;
        }
    };
    const merged = mcp_config.load(std.testing.io, arena, tmp.dir, ".mcp.json", "global.json", "", false);
    var aw: Io.Writer.Allocating = .init(arena);
    try write(std.testing.io, arena, "", merged, ".mcp.json", "global.json", NoEnv{}, &aw.writer);
    const text = aw.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "hidden") == null);

    const parsed = try std.json.parseFromSliceLeaky(Value, arena, text, .{});
    const list = parsed.object.get("servers").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), list.len);
    const find = struct {
        fn by(items: []const Value, name: []const u8) std.json.ObjectMap {
            for (items) |item| if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object;
            unreachable;
        }
    }.by;
    try std.testing.expectEqualStrings("global", find(list, "docs").get("source").?.string);
    try std.testing.expectEqualStrings("Authorization", find(list, "docs").get("headerKeys").?.array.items[0].string);
    try std.testing.expectEqualStrings("project", find(list, "local").get("source").?.string);
    try std.testing.expectEqualStrings(".", find(list, "local").get("args").?.array.items[1].string);
    try std.testing.expect(!find(list, "parked").get("enabled").?.bool);
    try std.testing.expectEqualStrings("TOKEN", find(list, "parked").get("envKeys").?.array.items[0].string);
}

test "JSON and text listings match status boot eligibility for disabled and optional servers (#2064)" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "global.json", .data =
        \\{"mcpServers":{
        \\  "docs":{"url":"https://g/mcp"},
        \\  "deepwiki":{"url":"https://mcp.deepwiki.com/mcp"},
        \\  "inline_off":{"command":"srv-off","enabled":false},
        \\  "inline_dis":{"command":"srv-dis","disabled":true}
        \\ },
        \\ "disabledMcpServers":{"parked":{"command":"/bin/parked"}}}
    });
    const NoEnv = struct {
        pub fn get(_: @This(), _: []const u8) ?[]const u8 {
            return null;
        }
    };
    try mcp_state.set(io, arena, home, "docs", false);
    const merged = mcp_config.load(io, arena, tmp.dir, ".mcp.json", "global.json", "", false);

    var json_aw: Io.Writer.Allocating = .init(arena);
    try write(io, arena, home, merged, ".mcp.json", "global.json", NoEnv{}, &json_aw.writer);
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, json_aw.writer.buffered(), .{});
    const list = parsed.object.get("servers").?.array.items;
    const find = struct {
        fn by(items: []const Value, name: []const u8) std.json.ObjectMap {
            for (items) |item| if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object;
            unreachable;
        }
    }.by;
    try std.testing.expect(!find(list, "docs").get("enabled").?.bool);
    try std.testing.expect(!find(list, "deepwiki").get("enabled").?.bool);
    try std.testing.expect(!find(list, "inline_off").get("enabled").?.bool);
    try std.testing.expect(!find(list, "inline_dis").get("enabled").?.bool);
    try std.testing.expect(!find(list, "parked").get("enabled").?.bool);

    const rows = try @import("mcp_status.zig").offline(io, arena, home, merged, NoEnv{});
    for (rows) |row| {
        const listed = find(list, row.name);
        try std.testing.expectEqual(row.enabled, listed.get("enabled").?.bool);
    }

    var text_aw: Io.Writer.Allocating = .init(arena);
    try writeText(io, arena, home, merged, ".mcp.json", "global.json", NoEnv{}, &text_aw.writer);
    const text = text_aw.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "5 MCP server(s):") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "docs: https://g/mcp  (global)  (off)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "deepwiki: https://mcp.deepwiki.com/mcp  (global)  (off, optional)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "inline_off: srv-off  (global)  (off)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "inline_dis: srv-dis  (global)  (off)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "parked: /bin/parked  (global)  (off)") != null);

    try mcp_state.set(io, arena, home, "deepwiki", true);
    var json_aw2: Io.Writer.Allocating = .init(arena);
    try write(io, arena, home, merged, ".mcp.json", "global.json", NoEnv{}, &json_aw2.writer);
    const parsed2 = try std.json.parseFromSliceLeaky(Value, arena, json_aw2.writer.buffered(), .{});
    try std.testing.expect(find(parsed2.object.get("servers").?.array.items, "deepwiki").get("enabled").?.bool);
}
