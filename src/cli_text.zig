//! Runtime-only CLI text; decompression is confined to --help and
//! `graff changelog`. `--version` is one line (ADR 0364).
const std = @import("std");
const archive = @import("update_archive.zig");

pub const Text = enum { help, version, changelog };

/// Which text this invocation asks for, if any: --help wins over --version,
/// and `graff changelog` is the release history (`graff -p changelog` is a
/// prompt, so it has a one-shot prompt and is not this).
pub fn requested(flags: anytype) ?Text {
    if (flags.help_flag) return .help;
    if (flags.version_flag) return .version;
    const words = flags.positionals.items;
    if (flags.oneshot_prompt == null and words.len > 0 and std.mem.eql(u8, words[0], "changelog")) return .changelog;
    return null;
}

pub fn print(gpa: std.mem.Allocator, out: *std.Io.Writer, text: Text, version: []const u8) !void {
    if (text == .version) return out.print("graff {s}\n", .{version});
    const body = try archive.gunzip(gpa, if (text == .help) @embedFile("cli_help.gz") else @embedFile("cli_changelog.gz"));
    defer gpa.free(body);
    if (text == .changelog) try out.print("graff {s}\n\n", .{version});
    try out.writeAll(body);
}

test "compressed CLI text preserves help and changelog output; --version is one line" {
    const source = @import("cli_text_source.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try print(std.testing.allocator, &out.writer, .help, "test-version");
    try std.testing.expectEqualStrings(source.usage_text, out.written());
    out.clearRetainingCapacity();
    try print(std.testing.allocator, &out.writer, .version, "test-version");
    try std.testing.expectEqualStrings("graff test-version\n", out.written());
    out.clearRetainingCapacity();
    try print(std.testing.allocator, &out.writer, .changelog, "test-version");
    try std.testing.expectEqualStrings("graff test-version\n\n" ++ source.changelog_text, out.written());
}

test "requested: help beats version; changelog only as a command, not a -p prompt" {
    const Flags = @import("args.zig").Flags;
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(std.testing.allocator);
    try words.append(std.testing.allocator, "changelog");
    try std.testing.expectEqual(Text.help, requested(Flags{ .help_flag = true, .version_flag = true }).?);
    try std.testing.expectEqual(Text.version, requested(Flags{ .version_flag = true, .positionals = words }).?);
    try std.testing.expectEqual(Text.changelog, requested(Flags{ .positionals = words, .is_subcommand = true }).?);
    try std.testing.expect(requested(Flags{ .positionals = words, .print_flag = true, .oneshot_prompt = "changelog" }) == null);
    try std.testing.expect(requested(Flags{}) == null);
}

test "compressed CLI help respects the learn configuration" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try print(std.testing.allocator, &out.writer, .help, "unused");
    const learn_line = "  graff learn [help]                local mutate/evaluate/promote/rollback engine\n";
    try std.testing.expectEqual(@import("build_options").learn, std.mem.indexOf(u8, out.written(), learn_line) != null);
    try std.testing.expectEqual(!@import("build_options").minimal, std.mem.indexOf(u8, out.written(), "graff learn roster-grid") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "graff changelog") != null);
}
