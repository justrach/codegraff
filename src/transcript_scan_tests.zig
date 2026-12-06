//! transcript_scan.zig and the named outcomes of the readers built on it
//! (#441): the streamed digest is the writer's digest exactly, across chunk
//! boundaries and CRLF, and crash-tail recovery and index repair report each
//! way they decline as a distinct value. Reached through test_hooks.zig.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const index = @import("transcript_index.zig");
const recover = @import("transcript_recover.zig");
const scan = @import("transcript_scan.zig");
const tw = @import("transcript_writer.zig");

const testing = std.testing;

const Collect = struct {
    a: Allocator,
    lines: std.ArrayList(scan.Line) = .empty,
    fn visit(self: *Collect, line: scan.Line) void {
        self.lines.append(self.a, line) catch unreachable;
    }
};

fn scanBytes(io: Io, dir: Io.Dir, a: Allocator, data: []const u8) !struct { lines: []scan.Line, sum: scan.Summary } {
    try dir.writeFile(io, .{ .sub_path = "f.jsonl", .data = data });
    var c: Collect = .{ .a = a };
    const sum = try scan.scan(io, dir, "f.jsonl", 0, 1, &c, Collect.visit);
    return .{ .lines = c.lines.items, .sum = sum };
}

test "scan: the streamed digest equals the writer's digest, across chunks and CRLF" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Lines that straddle the 64 KiB chunk, one several chunks long, a run of
    // '\r' split across a chunk boundary, an interior '\r', an empty line, a
    // CRLF line, and a torn tail.
    const long = try a.alloc(u8, scan.chunk_bytes * 3 + 17);
    for (long, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    const pad = try a.alloc(u8, scan.chunk_bytes - 5);
    @memset(pad, 'p');
    const parts = [_][]const u8{ "{\"a\":1}", long, pad, "x\r\r\r\r\r\r\r\r", "in\rside", "", "crlf\r", "\r\r" };
    var data: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        try data.appendSlice(a, p);
        try data.append(a, '\n');
    }
    try data.appendSlice(a, "torn\r");
    const got = try scanBytes(io, tmp.dir, a, data.items);

    try testing.expectEqual(parts.len, got.sum.lines);
    try testing.expect(got.sum.torn);
    try testing.expectEqual(@as(u64, data.items.len), got.sum.size);
    try testing.expectEqual(parts.len + 1, got.lines.len);
    var offset: u64 = 0;
    for (parts, got.lines[0..parts.len], 1..) |p, line, n| {
        try testing.expectEqual(n, line.number);
        try testing.expectEqual(offset, line.offset);
        try testing.expectEqual(@as(u64, p.len), line.len);
        try testing.expect(line.complete);
        const trimmed = std.mem.trimEnd(u8, p, "\r");
        try testing.expectEqual(tw.digest(trimmed), line.digest);
        try testing.expectEqual(trimmed.len == 0, line.empty);
        offset += p.len + 1;
    }
    const torn = got.lines[parts.len];
    try testing.expect(!torn.complete);
    try testing.expectEqual(tw.digest("torn"), torn.digest);

    // A missing file and an unreadable one are different errors.
    var c: Collect = .{ .a = a };
    try testing.expectError(error.Missing, scan.scan(io, tmp.dir, "absent.jsonl", 0, 1, &c, Collect.visit));
    try tmp.dir.createDirPath(io, "a-dir.jsonl");
    try testing.expectError(error.Unreadable, scan.scan(io, tmp.dir, "a-dir.jsonl", 0, 1, &c, Collect.visit));
}

test "scan: digestValue hashes a message exactly as serialize-then-digest does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const big = try a.alloc(u8, 200 * 1024);
    @memset(big, 'q');
    const samples = [_][]const u8{
        "{\"role\":\"user\",\"content\":\"hi\"}",
        "{\"role\":\"tool\",\"content\":\"line\\nbreak \\u0001 \\\"quoted\\\" \xc3\xa9\"}",
        "[1,2,{\"x\":null,\"y\":[true,false]}]",
    };
    for (samples) |text| {
        const v = try std.json.parseFromSliceLeaky(Value, a, text, .{});
        try testing.expectEqual(tw.digest(tw.serialize(a, v).?), scan.digestValue(v).?);
    }
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "content", .{ .string = big });
    const v: Value = .{ .object = o };
    try testing.expectEqual(tw.digest(tw.serialize(a, v).?), scan.digestValue(v).?);
}

fn ser(a: Allocator, role: []const u8, text: []const u8) ![]const u8 {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "role", .{ .string = role });
    try o.put(a, "content", .{ .string = text });
    return tw.serialize(a, .{ .object = o }).?;
}

const tool_call = "{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"c\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}";

fn file(io: Io, dir: Io.Dir, a: Allocator, ls: []const []const u8, tail: []const u8) !void {
    var d: std.ArrayList(u8) = .empty;
    for (ls) |l| {
        try d.appendSlice(a, l);
        try d.append(a, '\n');
    }
    try d.appendSlice(a, tail);
    try dir.writeFile(io, .{ .sub_path = "t.jsonl", .data = d.items });
}

fn saved(a: Allocator, ls: []const []const u8) !std.json.Array {
    var out = std.json.Array.init(a);
    for (ls) |l| try out.append(try std.json.parseFromSliceLeaky(Value, a, l, .{}));
    return out;
}

test "crash-tail recovery names every way it declines" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    const one = try ser(a, "user", "one");
    const two = try ser(a, "assistant", "two");
    const ask = try ser(a, "user", "run it");

    var m = try saved(a, &.{one});
    try testing.expectEqual(recover.Outcome.missing, recover.fromPath(io, d, a, "t.jsonl", &m));
    try file(io, d, a, &.{}, "");
    try testing.expectEqual(recover.Outcome.empty, recover.fromPath(io, d, a, "t.jsonl", &m));
    try file(io, d, a, &.{ one, two }, "");
    try testing.expectEqual(recover.Outcome.no_pending_tool_call, recover.fromPath(io, d, a, "t.jsonl", &m));
    try file(io, d, a, &.{ one, ask, tool_call }, "{\"role\":");
    try testing.expectEqual(recover.Outcome.torn_tail, recover.fromPath(io, d, a, "t.jsonl", &m));
    try file(io, d, a, &.{ two, ask, tool_call }, "");
    try testing.expectEqual(recover.Outcome.anchor_missing, recover.fromPath(io, d, a, "t.jsonl", &m));
    var at_end = try saved(a, &.{ one, ask, tool_call });
    try file(io, d, a, &.{ one, ask, tool_call }, "");
    try testing.expectEqual(recover.Outcome.already_saved, recover.fromPath(io, d, a, "t.jsonl", &at_end));
    try file(io, d, a, &.{ one, "not json", tool_call }, "");
    try testing.expectEqual(recover.Outcome.unparseable, recover.fromPath(io, d, a, "t.jsonl", &m));
    try testing.expectEqual(@as(usize, 1), m.items.len); // nothing half-appended

    // More than max_suffix lines after the anchor.
    var long: std.ArrayList([]const u8) = .empty;
    try long.append(a, one);
    for (0..recover.max_suffix) |i| try long.append(a, try ser(a, "user", try std.fmt.allocPrint(a, "n{d}", .{i})));
    try long.append(a, tool_call);
    try file(io, d, a, long.items, "");
    try testing.expectEqual(recover.Outcome.suffix_too_long, recover.fromPath(io, d, a, "t.jsonl", &m));
    // Exactly max_suffix after it is still recovered.
    _ = long.orderedRemove(1);
    try file(io, d, a, long.items, "");
    try testing.expectEqual(recover.Outcome.recovered, recover.fromPath(io, d, a, "t.jsonl", &m));
    try testing.expectEqual(@as(usize, 1 + recover.max_suffix), m.items.len);

    // A suffix line longer than the parse ceiling is refused by name.
    const saved_max = scan.max_parse_line_bytes;
    defer scan.max_parse_line_bytes = saved_max;
    scan.max_parse_line_bytes = 64;
    var m2 = try saved(a, &.{one});
    try file(io, d, a, &.{ one, try ser(a, "user", "a prompt longer than sixty-four bytes, which is the shrunk ceiling"), tool_call }, "");
    try testing.expectEqual(recover.Outcome.line_too_long, recover.fromPath(io, d, a, "t.jsonl", &m2));
    try testing.expectEqual(@as(usize, 1), m2.items.len);
}

test "index repair names every way it declines, and tops up a short or torn index" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    const ls = [_][]const u8{ "{\"a\":1}", "{\"b\":22}", "{\"c\":333}" };
    try file(io, d, a, &ls, "");

    try testing.expectEqual(index.Outcome.no_transcript, index.repair(io, d, a, ".", "absent.jsonl", "absent.idx.jsonl"));
    // An index claiming more than the transcript holds is left alone.
    try d.writeFile(io, .{ .sub_path = "ahead.idx", .data = "{\"line\":9,\"offset\":900,\"bytes\":5}\n" });
    try testing.expectEqual(index.Outcome.index_ahead, index.repair(io, d, a, ".", "t.jsonl", "ahead.idx"));
    // One whose last row ends mid-line does not match this transcript.
    try d.writeFile(io, .{ .sub_path = "off.idx", .data = "{\"line\":1,\"offset\":0,\"bytes\":3}\n" });
    try testing.expectEqual(index.Outcome.index_mismatch, index.repair(io, d, a, ".", "t.jsonl", "off.idx"));
    // A tail with no row inside the window it reads is unreadable, not "empty".
    const junk = try a.alloc(u8, index.tail_window + 100);
    @memset(junk, 'j');
    try d.writeFile(io, .{ .sub_path = "junk.idx", .data = junk });
    try testing.expectEqual(index.Outcome.index_unreadable, index.repair(io, d, a, ".", "t.jsonl", "junk.idx"));

    // A short index whose last row was torn mid-write: topped up from the
    // last whole row, the torn fragment closed off on its own line.
    try d.writeFile(io, .{ .sub_path = "t.idx", .data = "{\"line\":1,\"offset\":0,\"bytes\":7,\"ts\":5}\n{\"line\":2,\"off" });
    try testing.expectEqual(index.Outcome.ok, index.repair(io, d, a, ".", "t.jsonl", "t.idx"));
    const got = try d.readFileAlloc(io, "t.idx", a, .limited(4096));
    try testing.expectEqualStrings(
        "{\"line\":1,\"offset\":0,\"bytes\":7,\"ts\":5}\n{\"line\":2,\"off\n" ++
            "{\"line\":2,\"offset\":8,\"bytes\":8}\n{\"line\":3,\"offset\":17,\"bytes\":9}\n",
        got,
    );
    // Level now: a second pass changes nothing.
    try testing.expectEqual(index.Outcome.ok, index.repair(io, d, a, ".", "t.jsonl", "t.idx"));
    try testing.expectEqualStrings(got, try d.readFileAlloc(io, "t.idx", a, .limited(4096)));
}
