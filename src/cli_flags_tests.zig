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
