//! A whole-file read by a worker can spill before it reaches the wire. Give the
//! reader source coordinates, without adding file access or changing raw bytes.
const std = @import("std");
const tools = @import("tools.zig");

pub fn eligible(call: tools.ToolCall) bool {
    if (!std.mem.eql(u8, call.name, "read_file") or call.input != .object) return false;
    for ([_][]const u8{ "start_line", "end_line", "contains", "compact" }) |key| {
        if (call.input.object.get(key)) |v| if (v != .null) return false;
    }
    const path = tools.strField(call.input, "path") orelse return false;
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".zig", ".py", ".rs", ".go", ".ts", ".tsx", ".js", ".jsx" }) |suffix| {
        if (std.mem.eql(u8, ext, suffix)) return true;
    }
    return false;
}

// Heuristic location hints, not a parser. Return just a name, never an argument,
// function body, constant value, comment, or partial UTF-8 sequence.
fn name(line: []const u8) ?[]const u8 {
    var s = std.mem.trim(u8, line, " \t\r");
    for ([_][]const u8{ "export ", "pub ", "async ", "inline ", "extern " }) |prefix| {
        if (std.mem.startsWith(u8, s, prefix)) s = s[prefix.len..];
    }
    if (std.mem.startsWith(u8, s, "test \"")) {
        const end = std.mem.indexOfScalarPos(u8, s, 6, '"') orelse return null;
        if (end > 110 or std.mem.indexOfAny(u8, s[6..end], "\\\t\x1b") != null) return null;
        if (!std.unicode.utf8ValidateSlice(s[0 .. end + 1])) return null;
        for (s[6..end]) |ch| if (ch < 32 or ch == 127) return null;
        return s[0 .. end + 1];
    }
    for ([_][]const u8{ "fn ", "func ", "def ", "function ", "class ", "struct ", "enum ", "interface " }) |prefix| {
        if (!std.mem.startsWith(u8, s, prefix)) continue;
        const tail = s[prefix.len..];
        var n: usize = 0;
        while (n < tail.len and (std.ascii.isAlphanumeric(tail[n]) or tail[n] == '_')) n += 1;
        return if (n > 0 and n <= 80) tail[0..n] else null;
    }
    return null;
}

/// Add an index only when the preview plus index fits the existing ceiling.
/// The input is the exact result of an already-authorized read, not a new read.
pub fn append(a: std.mem.Allocator, preview: []const u8, source: []const u8, limit: usize) []const u8 {
    return appendFor(a, preview, source, limit, false);
}

pub fn appendFor(a: std.mem.Allocator, preview: []const u8, source: []const u8, limit: usize, live_read: bool) []const u8 {
    if (preview.len >= limit or source.len > @import("read_file.zig").max_bytes) return preview;
    var storage: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(storage[0..@min(storage.len, limit - preview.len)]);
    w.writeAll(if (live_read) "\n[Declarations in the file just read for this turn; read additional ranges only if needed.]\n" else "\n[Source locations at read time — for current contents, read the relevant start_line/end_line ranges together.]\n") catch return preview;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    var count: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const decl = name(line) orelse continue;
        var entry_buf: [144]u8 = undefined;
        const entry = std.fmt.bufPrint(&entry_buf, "{d}: {s}\n", .{ number, decl }) catch continue;
        if (entry.len > w.buffer.len - w.end or count == 64) break;
        w.writeAll(entry) catch unreachable;
        count += 1;
    }
    if (count == 0) return preview;
    return std.mem.concat(a, u8, &.{ preview, w.buffered() }) catch preview;
}

test "worker read locations use original lines and never file values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src = "// location zero?\n\n  pub fn run(secret: u8) void {\n    const key = \"private\";\n}\n\ntest \"omitted case\" {\n}";
    const shown = append(arena.allocator(), "HANDLE", src, 2048);
    try std.testing.expect(std.mem.indexOf(u8, shown, "3: run\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "7: test \"omitted case\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "private") == null and std.mem.indexOf(u8, shown, "secret") == null);
    try std.testing.expectEqualStrings("HANDLE", append(arena.allocator(), "HANDLE", src, 20));
    try std.testing.expectEqualStrings("HANDLE", append(arena.allocator(), "HANDLE", "# no declarations", 2048));
}

test "worker read locations skip literal filters, slices and non-source files" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    for ([_][]const u8{ "{\"path\":\"lib.py\"}", "{\"path\":\"lib.py\",\"start_line\":10}", "{\"path\":\"lib.py\",\"contains\":\"class\"}", "{\"path\":\"debug.log\"}" }, 0..) |text, i| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a.allocator(), text, .{});
        try std.testing.expectEqual(i == 0, eligible(.{ .name = "read_file", .id = "one", .input = v }));
    }
}
