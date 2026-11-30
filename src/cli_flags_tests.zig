//! Tests for the argv flag table (ADR 0374).
const std = @import("std");
const cli_flags = @import("cli_flags.zig");

const FakeArgs = struct {
    items: []const []const u8,
    i: usize = 0,
    pub fn next(self: *FakeArgs) ?[]const u8 {
        if (self.i >= self.items.len) return null;
        defer self.i += 1;
        return self.items[self.i];
    }
};

test "split: --name=value cuts once at the first '='; short flags and plain flags stay whole" {
    const cases = [_]struct { arg: []const u8, name: []const u8, value: ?[]const u8 }{
        .{ .arg = "--model=gpt-x", .name = "--model", .value = "gpt-x" },
        .{ .arg = "--context-limit=agents_md_bytes=4096", .name = "--context-limit", .value = "agents_md_bytes=4096" },
        .{ .arg = "--goal=", .name = "--goal", .value = "" },
        .{ .arg = "--model", .name = "--model", .value = null },
        .{ .arg = "-p", .name = "-p", .value = null },
        .{ .arg = "-w=x", .name = "-w=x", .value = null },
        .{ .arg = "--orchestrator=auto", .name = "--orchestrator", .value = "auto" },
    };
    for (cases) |c| {
        const s = cli_flags.split(c.arg);
        try std.testing.expectEqualStrings(c.name, s.name);
        if (c.value) |v| try std.testing.expectEqualStrings(v, s.value.?) else try std.testing.expect(s.value == null);
    }
}

test "every value-taking flag takes its value inline or as the next argument" {
    for (cli_flags.table) |f| {
        if (f.arg != .value) continue;
        var none: FakeArgs = .{ .items = &.{} };
        const inline_arg = try std.fmt.allocPrint(std.testing.allocator, "{s}=v=1", .{f.name});
        defer std.testing.allocator.free(inline_arg);
        const s = cli_flags.split(inline_arg);
        try std.testing.expectEqualStrings(f.name, cli_flags.find(s.name).?.name);
        try std.testing.expect(!cli_flags.refusesInline(f, s));
        try std.testing.expectEqualStrings("v=1", cli_flags.value(s, &none).?);
        var next: FakeArgs = .{ .items = &.{"v"} };
        try std.testing.expectEqualStrings("v", cli_flags.value(cli_flags.split(f.name), &next).?);
        var empty: FakeArgs = .{ .items = &.{"not-taken"} };
        var buf: [64]u8 = undefined;
        const empty_inline = try std.fmt.bufPrint(&buf, "{s}=", .{f.name});
        try std.testing.expect(cli_flags.value(cli_flags.split(empty_inline), &empty) == null);
        try std.testing.expectEqual(@as(usize, 0), empty.i); // `--flag=` never swallows the next argument
    }
}

test "a switch given =value is refused; the two inline-optional flags accept it" {
    const yolo = cli_flags.find("--yolo").?;
    try std.testing.expect(cli_flags.refusesInline(yolo, cli_flags.split("--yolo=1")));
    try std.testing.expect(!cli_flags.refusesInline(yolo, cli_flags.split("--yolo")));
    try std.testing.expect(cli_flags.refusesInline(cli_flags.find("-p").?, cli_flags.split("--print=x")));
    for ([_][]const u8{ "--orchestrator=auto", "--unharnessed=off" }) |arg| {
        const s = cli_flags.split(arg);
        try std.testing.expect(!cli_flags.refusesInline(cli_flags.find(s.name).?, s));
    }
}

test "aliases resolve to their canonical flag; unknown spellings are unknown" {
    try std.testing.expectEqualStrings("--worktree", cli_flags.find("-w").?.name);
    try std.testing.expectEqualStrings("--old", cli_flags.find("--no-rlm").?.name);
    try std.testing.expectEqualStrings("--print", cli_flags.find("-p").?.name);
    try std.testing.expectEqualStrings("--continue", cli_flags.find("-c").?.name);
    for ([_][]const u8{ "--bogus", "--model=x", "-", "--", "-x", "--Model" }) |n| try std.testing.expect(cli_flags.find(n) == null);
}

test "command-owned flags are refused without their command and accepted with it" {
    const F = cli_flags.find;
    const cases = [_]struct { flag: []const u8, command: ?[]const u8, misplaced: bool }{
        .{ .flag = "--check", .command = null, .misplaced = true }, // `graff --check` used to start a session
        .{ .flag = "--check", .command = "update", .misplaced = false },
        .{ .flag = "--check", .command = "lsp", .misplaced = false }, // `graff lsp setup --check`
        .{ .flag = "--check", .command = "fix the bug", .misplaced = true },
        .{ .flag = "--force", .command = "update", .misplaced = false },
        .{ .flag = "--beta", .command = null, .misplaced = true },
        .{ .flag = "--port", .command = null, .misplaced = true }, // used to be silently ignored
        .{ .flag = "--port", .command = "serve", .misplaced = false },
        .{ .flag = "--port", .command = "mcp", .misplaced = true }, // `graff mcp serve --port` passes through instead
        .{ .flag = "--host", .command = "remote-control", .misplaced = true },
        .{ .flag = "--token", .command = "serve", .misplaced = false },
        .{ .flag = "--name", .command = "remote-control", .misplaced = false },
        .{ .flag = "--name", .command = null, .misplaced = true },
        .{ .flag = "--refresh", .command = "login", .misplaced = false },
        .{ .flag = "--refresh", .command = "models", .misplaced = false },
        .{ .flag = "--refresh", .command = null, .misplaced = true },
        .{ .flag = "--model", .command = null, .misplaced = false }, // global flags have no owner
        .{ .flag = "--yolo", .command = "serve", .misplaced = false },
    };
    for (cases) |c| {
        errdefer std.debug.print("{s} with {?s}\n", .{ c.flag, c.command });
        try std.testing.expectEqual(c.misplaced, cli_flags.misplaced(F(c.flag).?, c.command));
    }
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cli_flags.writeMisplaced(&w, F("--check").?);
    try std.testing.expectEqualStrings("--check only works with graff update or graff lsp", w.buffered());
}

test "every flag owner is a real command; worktree arguments pass through" {
    const cmds = @import("cli_commands.zig");
    for (cli_flags.table) |f| for (f.owners) |o| {
        errdefer std.debug.print("{s} owner {s}\n", .{ f.name, o });
        try std.testing.expect(cmds.find(o) != null);
    };
    for ([_][]const u8{ "worktree", "mcp", "keys", "harness-tree" }) |c| try std.testing.expect(cli_flags.passesThrough(c));
    for ([_][]const u8{ "update", "serve", "login", "fix" }) |c| try std.testing.expect(!cli_flags.passesThrough(c));
}

test "inRange enforces the documented ranges of --until, --port and --experiment" {
    const inRange = cli_flags.inRange;
    try std.testing.expectEqual(@as(?u8, 0), inRange(u8, "0", 0, 100));
    try std.testing.expectEqual(@as(?u8, 100), inRange(u8, "100", 0, 100));
    try std.testing.expect(inRange(u8, "101", 0, 100) == null);
    try std.testing.expect(inRange(u8, "250", 0, 100) == null); // used to be accepted as an --until target
    try std.testing.expect(inRange(u8, "-1", 0, 100) == null);
    try std.testing.expect(inRange(u8, "ninety", 0, 100) == null);
    try std.testing.expect(inRange(u16, "0", 1, 65535) == null); // --port 0 used to be accepted
    try std.testing.expectEqual(@as(?u16, 1), inRange(u16, "1", 1, 65535));
    try std.testing.expectEqual(@as(?u16, 65535), inRange(u16, "65535", 1, 65535));
    try std.testing.expect(inRange(u16, "65536", 1, 65535) == null);
    try std.testing.expect(inRange(u8, "0", 1, 16) == null);
    try std.testing.expect(inRange(u8, "17", 1, 16) == null);
    try std.testing.expectEqual(@as(?u8, 16), inRange(u8, "16", 1, 16));
    // --compact-at keeps its own parser; it already enforces 10-95.
    const compact_at = @import("compact_at.zig");
    try std.testing.expect(compact_at.parse("9") == null and compact_at.parse("96") == null and compact_at.parse("80").? == 80);
}

test "no spelling appears twice in the flag table" {
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(std.testing.allocator);
    for (cli_flags.table) |f| {
        try seen.append(std.testing.allocator, f.name);
        try seen.appendSlice(std.testing.allocator, f.aliases);
    }
    for (seen.items, 0..) |a, i| for (seen.items[i + 1 ..]) |b| {
        errdefer std.debug.print("duplicate flag spelling {s}\n", .{a});
        try std.testing.expect(!std.mem.eql(u8, a, b));
    };
}

/// Flags deliberately left out of `--help`: internal PTY self-test switches.
const hidden_from_help = [_][]const u8{ "--selftest-spinner", "--selftest-markdown" };

/// Flags deliberately left out of the `--schema` flag list, which describes
/// how an SDK client launches a session. Command-owned flags (`owners`) are
/// left out too: they configure a command (`graff serve --port`), not a session.
const not_session_flags = [_][]const u8{
    "--help", "--version", "--schema", // print and exit; no session
    "--selftest-spinner", "--selftest-markdown", // internal PTY self-tests
};

fn listed(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

test "drift: every flag the parser accepts is in --help and, unless allow-listed, in --schema" {
    const usage = @import("cli_text_source.zig").usage_text;
    const schema_flags = @import("schema_protocol.zig").flags;
    const mentions = @import("cli_commands_tests.zig").mentions;
    for (cli_flags.table) |f| {
        errdefer std.debug.print("flag {s} drifted\n", .{f.name});
        if (!listed(&hidden_from_help, f.name)) {
            try std.testing.expect(mentions(usage, f.name));
            for (f.aliases) |a| try std.testing.expect(mentions(usage, a));
        }
        if (f.owners.len == 0 and !listed(&not_session_flags, f.name)) {
            var buf: [96]u8 = undefined;
            const entry = try std.fmt.bufPrint(&buf, "{{\"flag\": \"{s}\"", .{f.name});
            try std.testing.expect(std.mem.indexOf(u8, schema_flags, entry) != null);
        }
    }
    // The allow-lists name real flags, so a rename cannot leave them stale.
    for (hidden_from_help ++ not_session_flags) |n| try std.testing.expect(cli_flags.find(n) != null);
}

test "drift: the --schema flag list is valid JSON and names only accepted flags" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @import("schema_protocol.zig").flags, .{});
    defer parsed.deinit();
    for (parsed.value.array.items) |entry| {
        const name = entry.object.get("flag").?.string;
        errdefer std.debug.print("--schema lists {s}\n", .{name});
        try std.testing.expect(cli_flags.find(name) != null);
    }
}
