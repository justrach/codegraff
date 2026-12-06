//! Transcript READ paths are bounded (#441): an over-cap generation, a line
//! longer than any read buffer, a multi-megabyte line and a torn tail are all
//! seeded, indexed and recovered correctly, and the memory each reader takes is
//! enforced here with an allocator far smaller than the file. Reached through
//! test_hooks.zig.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const Agent = @import("agent.zig").Agent;
const files = @import("transcript_files.zig");
const index = @import("transcript_index.zig");
const tool_spill = @import("tool_spill.zig");
const transcript = @import("session_transcript.zig");
const tw = @import("transcript_writer.zig");

const testing = std.testing;
const S = ".graff/sessions";

fn msg(arena: Allocator, role: []const u8, text: []const u8) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(arena, "role", .{ .string = role });
    try o.put(arena, "content", .{ .string = text });
    return .{ .object = o };
}

fn agentFor(arena: Allocator, name: []const u8) Agent {
    var root: Agent = undefined;
    root.gpa = testing.allocator;
    root.io = testing.io;
    root.sub = false;
    root.session_name = name;
    root.messages = std.json.Array.init(arena);
    root.provider.model = "fixture-model";
    root.tracer = null;
    return root;
}

/// A message whose serialized line is about `n` bytes.
fn bigMsg(arena: Allocator, role: []const u8, tag: []const u8, n: usize) !Value {
    const body = try arena.alloc(u8, n);
    @memset(body, 'x');
    @memcpy(body[0..tag.len], tag);
    return msg(arena, role, body);
}

/// Write `msgs` to `path` exactly as the writer would (one serialized line
/// each), plus `tail` (a torn partial line, or "").
fn writeLines(io: Io, dir: Io.Dir, a: Allocator, path: []const u8, msgs: []const Value, tail: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    for (msgs) |m| {
        try out.appendSlice(a, tw.serialize(a, m).?);
        try out.append(a, '\n');
    }
    try out.appendSlice(a, tail);
    if (std.fs.path.dirname(path)) |d| try dir.createDirPath(io, d);
    try dir.writeFile(io, .{ .sub_path = path, .data = out.items });
}

fn readAll(io: Io, dir: Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(io, path, testing.allocator, .limited(64 << 20));
}

/// Every index row names the line it claims, by number, offset and length, and
/// every complete line has exactly one row.
fn expectIndexed(io: Io, dir: Io.Dir, a: Allocator, tp: []const u8, ip: []const u8) !usize {
    const t = try readAll(io, dir, tp);
    defer testing.allocator.free(t);
    const ix = try readAll(io, dir, ip);
    defer testing.allocator.free(ix);
    var starts: std.ArrayList(usize) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, t, at, '\n')) |nl| {
        try starts.append(a, at);
        at = nl + 1;
    }
    var rows: usize = 0;
    var it = std.mem.splitScalar(u8, ix, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const r = index.parseRow(a, line) orelse return error.TestUnexpectedResult;
        rows += 1;
        try testing.expectEqual(rows, r.line);
        try testing.expectEqual(starts.items[r.line - 1], r.offset);
        try testing.expectEqual(@as(u8, '\n'), t[r.offset + r.bytes]);
    }
    try testing.expectEqual(starts.items.len, rows);
    return rows;
}

fn reset() void {
    transcript.resetForTest();
    tool_spill.resetForTest();
}

test "bounds: no generation grows past the cap except by one message that alone exceeds it" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    reset();
    const saved_cap = tw.cap_bytes;
    defer {
        tw.cap_bytes = saved_cap;
        reset();
    }
    tw.cap_bytes = 1000;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root = agentFor(a, "cap");
    // One save that adds three 400-byte messages at once (a resumed history, a
    // tool batch): before, the whole batch landed in one 1.2 KB generation.
    for (0..3) |i| try root.messages.append(try bigMsg(a, "user", try std.fmt.allocPrint(a, "batch-{d}", .{i}), 400));
    transcript.record(&root, tmp.dir, "cap");
    // A message larger than the cap on its own: the one allowed excess.
    try root.messages.append(try bigMsg(a, "tool", "huge", 2500));
    try root.messages.append(try bigMsg(a, "assistant", "after", 300));
    transcript.record(&root, tmp.dir, "cap");

    var lines: usize = 0;
    var paths: std.ArrayList([]const u8) = .empty;
    for (files.generations(io, tmp.dir, a, S, "cap")) |n| try paths.append(a, try files.path(a, S, .{ .owner = "cap", .gen = n }));
    try paths.append(a, try files.path(a, S, .{ .owner = "cap" }));
    for (paths.items) |p| {
        const data = try readAll(io, tmp.dir, p);
        defer testing.allocator.free(data);
        const n = std.mem.count(u8, data, "\n");
        lines += n;
        // Over the cap only as a single line that is itself over the cap.
        if (data.len > tw.cap_bytes) try testing.expectEqual(@as(usize, 1), n);
    }
    try testing.expectEqual(@as(usize, 5), lines);
}

test "bounds: an over-cap live generation is seeded fully, so a resume appends nothing" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    reset();
    const saved_cap = tw.cap_bytes;
    defer {
        tw.cap_bytes = saved_cap;
        reset();
    }
    tw.cap_bytes = 1000;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Written by an older build: 3 KB in one generation against a 1 KB cap.
    var root = agentFor(a, "over");
    for (0..6) |i| try root.messages.append(try bigMsg(a, "user", try std.fmt.allocPrint(a, "old-{d}", .{i}), 500));
    const live = try files.path(a, S, .{ .owner = "over" });
    try writeLines(io, tmp.dir, a, live, root.messages.items, "");
    const before = try readAll(io, tmp.dir, live);
    defer testing.allocator.free(before);

    transcript.record(&root, tmp.dir, "over"); // the resume
    const after = try readAll(io, tmp.dir, live);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(@as(usize, 6), transcript.lineCount());
    try testing.expectEqual(@as(usize, 6), try expectIndexed(io, tmp.dir, a, live, try index.pathFor(a, S, "over", null)));
}

fn toolCall(a: Allocator) !Value {
    return std.json.parseFromSliceLeaky(Value, a,
        \\{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make\"}"}}]}
    , .{});
}

test "bounds: crash-tail recovery works on an over-cap generation" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    reset();
    const saved_cap = tw.cap_bytes;
    defer {
        tw.cap_bytes = saved_cap;
        reset();
    }
    tw.cap_bytes = 1000;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var all = std.json.Array.init(a);
    for (0..4) |i| try all.append(try bigMsg(a, "user", try std.fmt.allocPrint(a, "saved-{d}", .{i}), 600));
    try all.append(try msg(a, "user", "run make"));
    try all.append(try toolCall(a));
    const live = try files.path(a, S, .{ .owner = "crash" });
    try writeLines(io, tmp.dir, a, live, all.items, "");

    var saved = std.json.Array.init(a);
    for (all.items[0..4]) |m| try saved.append(m);
    try testing.expectEqual(transcript.RecoverOutcome.recovered, transcript.recoverCrashTailFromPath(io, tmp.dir, a, live, &saved));
    try testing.expectEqual(@as(usize, 6), saved.items.len);
}

test "bounds: a line longer than the read buffer, a multi-megabyte line and a torn tail" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    reset();
    defer reset();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root = agentFor(a, "long");
    try root.messages.append(try msg(a, "user", "short"));
    try root.messages.append(try bigMsg(a, "tool", "over-buffer", 200 * 1024));
    try root.messages.append(try bigMsg(a, "tool", "multi-mb", 3 * 1024 * 1024));
    try root.messages.append(try msg(a, "assistant", "done"));
    const live = try files.path(a, S, .{ .owner = "long" });
    // A torn final line: a crash mid-append left half a message.
    try writeLines(io, tmp.dir, a, live, root.messages.items, "{\"role\":\"user\",\"cont");
    const ip = try index.pathFor(a, S, "long", null);

    // Index repair alone: four rows, none for the torn tail.
    try testing.expect(index.repair(io, tmp.dir, a, S, live, ip) == .ok);
    try testing.expectEqual(@as(usize, 4), try expectIndexed(io, tmp.dir, a, live, ip));

    // Seeding: every complete line hashed, so the resume appends nothing.
    const before = try readAll(io, tmp.dir, live);
    defer testing.allocator.free(before);
    transcript.record(&root, tmp.dir, "long");
    const after = try readAll(io, tmp.dir, live);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(@as(usize, 4), transcript.liveLineCount());
}

test "bounds: seed, index repair and crash-tail recovery run in far less memory than the file" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    reset();
    defer reset();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // ~4 MiB on disk: two 2 MiB lines, then an uncommitted tool batch.
    var all = std.json.Array.init(a);
    try all.append(try bigMsg(a, "tool", "big-1", 2 * 1024 * 1024));
    try all.append(try bigMsg(a, "tool", "big-2", 2 * 1024 * 1024));
    try all.append(try msg(a, "user", "run make"));
    try all.append(try toolCall(a));
    const live = try files.path(a, S, .{ .owner = "mem" });
    try writeLines(io, tmp.dir, a, live, all.items, "");
    const ip = try index.pathFor(a, S, "mem", null);

    // 256 KiB for each reader's own allocations: a sixteenth of the file.
    const budget = 256 * 1024;
    const buf = try testing.allocator.alloc(u8, budget);
    defer testing.allocator.free(buf);

    var fba: std.heap.FixedBufferAllocator = .init(buf);
    try testing.expect(index.repair(io, tmp.dir, fba.allocator(), S, live, ip) == .ok);
    try testing.expectEqual(@as(usize, 4), try expectIndexed(io, tmp.dir, a, live, ip));

    fba.reset();
    var w: tw.Writer = .{};
    defer w.detach();
    w.attach(io, tmp.dir, fba.allocator(), S, "mem");
    try testing.expectEqual(@as(usize, 4), w.total);
    try testing.expectEqual(@as(usize, 4), w.lines);
    try testing.expect(w.lines_known);

    fba.reset();
    var saved = std.json.Array.init(fba.allocator());
    // The committed history the session file holds: its last message is the
    // second big line, which recovery must find without loading the file.
    try saved.append(all.items[1]);
    try testing.expect(transcript.recoverCrashTailFromPath(io, tmp.dir, fba.allocator(), live, &saved) == .recovered);
    try testing.expectEqual(@as(usize, 3), saved.items.len);
}
