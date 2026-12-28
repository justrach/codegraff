//! Streaming JSON scanner for foreign harness MCP config files (e.g.
//! `~/.claude.json`), avoiding a full `std.json.Value` DOM allocation when
//! only `mcpServers` and `projects[cwd].mcpServers` are needed.

const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

fn pathEq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, "/\\"), std.mem.trimEnd(u8, b, "/\\"));
}

fn putServers(arena: Allocator, servers: *std.json.ObjectMap, found: *bool, v: ?Value) void {
    const obj = if (v) |x| (if (x == .object) x.object else return) else return;
    var it = obj.iterator();
    while (it.next()) |e| {
        if (servers.get(e.key_ptr.*) != null) continue;
        if (e.value_ptr.* != .object) continue;
        servers.put(arena, e.key_ptr.*, e.value_ptr.*) catch continue;
        found.* = true;
    }
}

fn parseValue(arena: Allocator, scanner: *std.json.Scanner) ?Value {
    return Value.jsonParse(arena, scanner, .{
        .allocate = .alloc_always,
        .max_value_len = std.json.default_max_value_len,
    }) catch null;
}

/// Extract `mcpServers` and (when `cwd != null`) `projects[cwd].mcpServers`
/// while validating the full document so malformed trailing input is rejected
/// just like `std.json.parseFromSliceLeaky`.
pub fn ingest(arena: Allocator, servers: *std.json.ObjectMap, found: *bool, text: []const u8, cwd: ?[]const u8) void {
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    defer scanner.deinit();
    if ((scanner.next() catch return) != .object_begin) return;

    var top_servers: ?Value = null;
    var proj_servers: std.ArrayList(Value) = .empty;
    while (true) {
        const tok = scanner.peekNextTokenType() catch return;
        if (tok == .object_end) {
            _ = scanner.next() catch return;
            break;
        }
        if (tok != .string) return;
        const key = switch (scanner.nextAlloc(arena, .alloc_if_needed) catch return) {
            .string, .allocated_string => |s| s,
            else => return,
        };
        if (std.mem.eql(u8, key, "mcpServers")) {
            top_servers = parseValue(arena, &scanner) orelse return;
        } else if (cwd != null and std.mem.eql(u8, key, "projects")) {
            const ptok = scanner.peekNextTokenType() catch return;
            if (ptok != .object_begin) {
                scanner.skipValue() catch return;
                continue;
            }
            _ = scanner.next() catch return;
            while (true) {
                const ktok = scanner.peekNextTokenType() catch return;
                if (ktok == .object_end) {
                    _ = scanner.next() catch return;
                    break;
                }
                if (ktok != .string) return;
                const proj_key = switch (scanner.nextAlloc(arena, .alloc_if_needed) catch return) {
                    .string, .allocated_string => |s| s,
                    else => return,
                };
                if (!pathEq(proj_key, cwd.?)) {
                    scanner.skipValue() catch return;
                    continue;
                }
                const vtok = scanner.peekNextTokenType() catch return;
                if (vtok != .object_begin) {
                    scanner.skipValue() catch return;
                    continue;
                }
                _ = scanner.next() catch return;
                while (true) {
                    const itok = scanner.peekNextTokenType() catch return;
                    if (itok == .object_end) {
                        _ = scanner.next() catch return;
                        break;
                    }
                    if (itok != .string) return;
                    const inner_key = switch (scanner.nextAlloc(arena, .alloc_if_needed) catch return) {
                        .string, .allocated_string => |s| s,
                        else => return,
                    };
                    if (std.mem.eql(u8, inner_key, "mcpServers")) {
                        const val = parseValue(arena, &scanner) orelse return;
                        proj_servers.append(arena, val) catch return;
                    } else {
                        scanner.skipValue() catch return;
                    }
                }
            }
        } else {
            scanner.skipValue() catch return;
        }
    }
    if ((scanner.next() catch return) != .end_of_document) return;

    putServers(arena, servers, found, top_servers);
    for (proj_servers.items) |pv| putServers(arena, servers, found, pv);
}

const testing = std.testing;

test "plugin_mcp_json: extracts top-level and matching project servers while skipping unrelated fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const doc =
        \\{
        \\  "hugeHistory": [{"a": 1, "b": "ignored"}, {"c": true}],
        \\  "projects": {
        \\    "/other/repo": {"mcpServers": {"skip": {"command": "no"}}, "notes": "x"},
        \\    "/work/repo/": {"history": [1, 2, 3], "mcpServers": {"shared": {"command": "proj"}, "only_proj": {"url": "https://p.example"}}}
        \\  },
        \\  "mcpServers": {"shared": {"command": "top"}, "only_top": {"command": "t"}}
        \\}
    ;
    var servers: std.json.ObjectMap = .empty;
    var found = false;
    try servers.put(a, "only_top", .{ .string = "existing" });
    ingest(a, &servers, &found, doc, "/work/repo");
    try testing.expect(found);
    try testing.expectEqual(@as(usize, 3), servers.count());
    try testing.expectEqualStrings("existing", servers.get("only_top").?.string);
    // Top-level beats project entry on the same key (same order as prior DOM ingest).
    try testing.expectEqualStrings("top", servers.get("shared").?.object.get("command").?.string);
    try testing.expectEqualStrings("https://p.example", servers.get("only_proj").?.object.get("url").?.string);
    try testing.expect(servers.get("skip") == null);
}

test "plugin_mcp_json: rejects malformed JSON later in the document and trailing garbage" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    for ([_][]const u8{
        "{\"mcpServers\":{\"a\":{\"command\":\"x\"}},\"broken\":",
        "{\"mcpServers\":{\"a\":{\"command\":\"x\"}}} trailing",
        "[]",
    }) |bad| {
        var servers: std.json.ObjectMap = .empty;
        var found = false;
        ingest(a, &servers, &found, bad, "/work/repo");
        try testing.expect(!found);
        try testing.expectEqual(@as(usize, 0), servers.count());
    }
}
