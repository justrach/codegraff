//! The transcript's sidecar index (#441): one row per line, in agreement with
//! its transcript through rotation and rename, rebuilt (positions only) where
//! it is missing or short, and never a change to the transcript's own bytes.
//! Reached through test_hooks.zig.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const Agent = @import("agent.zig").Agent;
const files = @import("transcript_files.zig");
const git_head = @import("git_head.zig");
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

/// Every row of `idx_path` names one line of `transcript_path` by number, and
/// its offset/bytes are exactly where that line sits. Also returns the parsed
/// rows' JSON objects so callers can check metadata.
pub fn expectAgrees(io: Io, dir: Io.Dir, a: Allocator, transcript_path: []const u8, idx_path: []const u8) ![]const std.json.ObjectMap {
    const t = try dir.readFileAlloc(io, transcript_path, a, .limited(1 << 22));
    const ix = try dir.readFileAlloc(io, idx_path, a, .limited(1 << 22));
    var starts: std.ArrayList(usize) = .empty;
    var lens: std.ArrayList(usize) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, t, at, '\n')) |nl| {
        try starts.append(a, at);
        try lens.append(a, nl - at);
        at = nl + 1;
    }
    var rows: std.ArrayList(std.json.ObjectMap) = .empty;
    var it = std.mem.splitScalar(u8, ix, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const r = index.parseRow(a, line) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(rows.items.len + 1, r.line); // one row per line, in order
        try testing.expectEqual(starts.items[r.line - 1], r.offset);
        try testing.expectEqual(lens.items[r.line - 1], r.bytes);
        // The row points at a whole message.
        _ = try std.json.parseFromSliceLeaky(Value, a, t[r.offset..][0..r.bytes], .{});
        try rows.append(a, (try std.json.parseFromSliceLeaky(Value, a, line, .{})).object);
    }
    try testing.expectEqual(starts.items.len, rows.items.len);
    return rows.items;
}

fn expectAllAgree(io: Io, dir: Io.Dir, a: Allocator, dir_rel: []const u8, owner: []const u8) !usize {
    var lines: usize = 0;
    for (files.generations(io, dir, a, dir_rel, owner)) |n| {
        const rows = try expectAgrees(io, dir, a, try files.path(a, dir_rel, .{ .owner = owner, .gen = n }), try index.pathFor(a, dir_rel, owner, n));
        lines += rows.len;
    }
    const rows = try expectAgrees(io, dir, a, try files.path(a, dir_rel, .{ .owner = owner }), try index.pathFor(a, dir_rel, owner, null));
    return lines + rows.len;
}

test "rows carry position always and metadata only when known" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bare = try index.rows(a, 3, 100, &.{ 5, 7 }, .{});
    try testing.expectEqualStrings("{\"line\":3,\"offset\":100,\"bytes\":5}\n{\"line\":4,\"offset\":106,\"bytes\":7}\n", bare);
    const full = try index.rows(a, 1, 0, &.{2}, .{ .ts_ms = 9, .head = "ab", .branch = "main", .model = "m", .trajectory = "t" });
    try testing.expectEqualStrings("{\"line\":1,\"offset\":0,\"bytes\":2,\"ts\":9,\"head\":\"ab\",\"branch\":\"main\",\"model\":\"m\",\"trajectory\":\"t\"}\n", full);
}

test "index and transcript agree line for line across rotations, with metadata on live rows" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    transcript.resetForTest();
    tool_spill.resetForTest();
    const saved_cap = tw.cap_bytes;
    defer {
        tw.cap_bytes = saved_cap;
        transcript.resetForTest();
        tool_spill.resetForTest();
    }
    tw.cap_bytes = 300;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root = agentFor(a, "ix");
    for (0..30) |i| {
        try root.messages.append(try msg(a, "user", try std.fmt.allocPrint(a, "message number {d} for the index", .{i})));
        transcript.record(&root, tmp.dir, "ix");
    }
    try testing.expect(files.generations(io, tmp.dir, a, S, "ix").len >= 2);
    try testing.expectEqual(@as(usize, 30), try expectAllAgree(io, tmp.dir, a, S, "ix"));

    const rows = try expectAgrees(io, tmp.dir, a, try files.path(a, S, .{ .owner = "ix" }), try index.pathFor(a, S, "ix", null));
    const r = rows[rows.len - 1];
    try testing.expectEqualStrings("fixture-model", r.get("model").?.string);
    try testing.expect(r.get("ts").?.integer > 0);
    // HEAD is whatever checkout the test runs in: absent, or a full object id.
    if (r.get("head")) |h| try testing.expect(h.string.len == 40 or h.string.len == 64);
    // Trajectories are not being recorded here, so no id is claimed.
    try testing.expect(r.get("trajectory") == null);
    // The transcript itself carries none of it.
    const live = try tmp.dir.readFileAlloc(io, try files.path(a, S, .{ .owner = "ix" }), a, .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, live, "\"offset\"") == null);
}

test "index and transcript agree after a compaction and the rename" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    transcript.resetForTest();
    tool_spill.resetForTest();
    const saved_cap = tw.cap_bytes;
    defer {
        tw.cap_bytes = saved_cap;
        transcript.resetForTest();
        tool_spill.resetForTest();
    }
    tw.cap_bytes = 300;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root = agentFor(a, "session-1");
    for (0..12) |i| {
        try root.messages.append(try msg(a, "user", try std.fmt.allocPrint(a, "before the rename {d} padding", .{i})));
        transcript.record(&root, tmp.dir, "session-1");
    }
    var fresh = std.json.Array.init(a);
    try fresh.append(try msg(a, "user", "[summary]"));
    try fresh.append(root.messages.items[root.messages.items.len - 1]);
    root.messages = fresh;
    transcript.record(&root, tmp.dir, "session-1");

    try testing.expect(transcript.nameFree(io, tmp.dir, a, "named"));
    try testing.expect(transcript.rename(io, tmp.dir, a, "session-1", "named"));
    try testing.expect(!transcript.nameFree(io, tmp.dir, a, "named"));
    root.session_name = "named";
    try root.messages.append(try msg(a, "assistant", "after the rename"));
    transcript.record(&root, tmp.dir, "named");

    try testing.expectEqual(@as(usize, 14), try expectAllAgree(io, tmp.dir, a, S, "named"));
    try testing.expectEqual(@as(usize, 0), files.group(io, tmp.dir, a, S, "session-1").len);
}

test "an older session's missing or short index is rebuilt with positions only" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    transcript.resetForTest();
    tool_spill.resetForTest();
    defer transcript.resetForTest();
    defer tool_spill.resetForTest();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // A pre-index session: a rotated generation and a live one, no index at
    // all, and a resumed history that is already on disk.
    var root = agentFor(a, "legacy");
    try root.messages.append(try msg(a, "user", "old one"));
    try root.messages.append(try msg(a, "assistant", "old two"));
    const l1 = tw.serialize(a, root.messages.items[0]).?;
    const l2 = tw.serialize(a, root.messages.items[1]).?;
    try tmp.dir.createDirPath(io, S);
    try tmp.dir.writeFile(io, .{ .sub_path = S ++ "/legacy.transcript.1.jsonl", .data = "{\"role\":\"user\",\"content\":\"gen one\"}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = S ++ "/legacy.transcript.jsonl", .data = try std.mem.concat(a, u8, &.{ l1, "\n", l2, "\n" }) });

    try root.messages.append(try msg(a, "user", "new three"));
    transcript.record(&root, tmp.dir, "legacy");

    try testing.expectEqual(@as(usize, 4), try expectAllAgree(io, tmp.dir, a, S, "legacy"));
    const rows = try expectAgrees(io, tmp.dir, a, try files.path(a, S, .{ .owner = "legacy" }), try index.pathFor(a, S, "legacy", null));
    // Rebuilt rows invent nothing: no time, commit or model they cannot know.
    for (rows[0..2]) |r| {
        try testing.expect(r.get("ts") == null and r.get("model") == null and r.get("head") == null);
    }
    try testing.expectEqualStrings("fixture-model", rows[2].get("model").?.string);
    const gen1 = try expectAgrees(io, tmp.dir, a, try files.path(a, S, .{ .owner = "legacy", .gen = 1 }), try index.pathFor(a, S, "legacy", 1));
    try testing.expect(gen1[0].get("ts") == null);

    // A short index (a crash between the two appends) is topped up, not
    // rewritten: the first row keeps its metadata.
    const ip = try index.pathFor(a, S, "legacy", null);
    const before = try tmp.dir.readFileAlloc(io, ip, a, .limited(1 << 16));
    const first_row_end = std.mem.indexOfScalar(u8, before, '\n').? + 1;
    try tmp.dir.writeFile(io, .{ .sub_path = ip, .data = before[0..first_row_end] });
    transcript.resetForTest(); // the next process attaches
    transcript.record(&root, tmp.dir, "legacy");
    const after = try tmp.dir.readFileAlloc(io, ip, a, .limited(1 << 16));
    try testing.expect(std.mem.startsWith(u8, after, before[0..first_row_end]));
    try testing.expectEqual(@as(usize, 3), (try expectAgrees(io, tmp.dir, a, try files.path(a, S, .{ .owner = "legacy" }), ip)).len);
}

test "HEAD is read from a git dir: branch ref, packed ref, detached, and absent" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const sha = "0123456789abcdef0123456789abcdef01234567";
    try tmp.dir.createDirPath(io, "g/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "g/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "g/refs/heads/main", .data = sha ++ "\n" });
    const g = try std.fs.path.join(a, &.{ root, "g" });
    const loose = git_head.readFrom(io, a, g, g);
    try testing.expectEqualStrings(sha, loose.sha.?);
    try testing.expectEqualStrings("main", loose.branch.?);

    try tmp.dir.writeFile(io, .{ .sub_path = "g/HEAD", .data = "ref: refs/heads/feature/x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "g/packed-refs", .data = "# pack-refs with: peeled\nffffffffffffffffffffffffffffffffffffffff refs/heads/other\n" ++ sha ++ " refs/heads/feature/x\n" });
    const packed_head = git_head.readFrom(io, a, g, g);
    try testing.expectEqualStrings(sha, packed_head.sha.?);
    try testing.expectEqualStrings("feature/x", packed_head.branch.?);

    try tmp.dir.writeFile(io, .{ .sub_path = "g/HEAD", .data = sha ++ "\n" });
    const detached = git_head.readFrom(io, a, g, g);
    try testing.expectEqualStrings(sha, detached.sha.?);
    try testing.expect(detached.branch == null);

    // An unborn branch has a name but no commit; garbage has neither.
    try tmp.dir.writeFile(io, .{ .sub_path = "g/HEAD", .data = "ref: refs/heads/unborn\n" });
    const unborn = git_head.readFrom(io, a, g, g);
    try testing.expect(unborn.sha == null);
    try testing.expectEqualStrings("unborn", unborn.branch.?);
    try tmp.dir.writeFile(io, .{ .sub_path = "g/HEAD", .data = "not a head\n" });
    try testing.expect(git_head.readFrom(io, a, g, g).sha == null);
    const nowhere = try std.fs.path.join(a, &.{ root, "missing" });
    try testing.expect(git_head.readFrom(io, a, nowhere, nowhere).sha == null);
}
