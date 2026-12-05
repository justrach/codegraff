//! The transcript's lifecycle (#441): file naming, and the sweep that ARCHIVES
//! a deleted session's transcript instead of deleting it. Reached through
//! test_hooks.zig (AGENTS.md: a test file nothing references never runs).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const files = @import("transcript_files.zig");
const session_sweep = @import("session_sweep.zig");
const tool_spill = @import("tool_spill.zig");
const transcript = @import("session_transcript.zig");

const testing = std.testing;

test "transcript filenames parse back to owner, generation and index" {
    const live = files.parse("s1.transcript.jsonl").?;
    try testing.expectEqualStrings("s1", live.owner);
    try testing.expect(live.gen == null and !live.idx);
    const g7 = files.parse("s1.transcript.7.jsonl").?;
    try testing.expectEqual(@as(?u32, 7), g7.gen);
    const gi = files.parse("s1.transcript.7.idx.jsonl").?;
    try testing.expect(gi.idx and gi.gen.? == 7);
    try testing.expect(files.parse("s1.transcript.idx.jsonl").?.idx);
    // An owner that itself looks like a transcript name still parses whole.
    try testing.expectEqualStrings("a.transcript.3", files.parse("a.transcript.3.transcript.jsonl").?.owner);
    try testing.expect(files.parse("s1.session.json") == null);
    try testing.expect(files.parse(".transcript.jsonl") == null);
    try testing.expect(files.parse("s1.transcript.0.jsonl") == null); // generations start at 1

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]files.Name{ .{ .owner = "x" }, .{ .owner = "x", .gen = 12 }, .{ .owner = "x", .gen = 2, .idx = true }, .{ .owner = "x", .idx = true } }) |n| {
        const back = files.parse(try files.basename(a, n)).?;
        try testing.expectEqualStrings(n.owner, back.owner);
        try testing.expectEqual(n.gen, back.gen);
        try testing.expectEqual(n.idx, back.idx);
    }

    // The sweep's classification: a `.sub` dir belongs to its root session,
    // the archive belongs to no one, and session files are never leftovers.
    try testing.expectEqualStrings("s1", session_sweep.leftoverOwner("s1", true).?);
    try testing.expectEqualStrings("s1", session_sweep.leftoverOwner("s1.sub", true).?);
    try testing.expect(session_sweep.classify("s1.sub", true).?.kind == .sub_dir);
    try testing.expect(session_sweep.leftoverOwner("archive", true) == null);
    try testing.expectEqualStrings("s1", session_sweep.leftoverOwner("s1.transcript.3.idx.jsonl", false).?);
    try testing.expectEqualStrings("s1", session_sweep.leftoverOwner("s1.session.json.journal", false).?);
    try testing.expectEqualStrings("s1", session_sweep.leftoverOwner("s1.session.json.journal.tmp", false).?);
    try testing.expect(session_sweep.leftoverOwner("s1.session.json", false) == null);
}

fn put(io: Io, dir: Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.createDirPath(io, d);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

fn exists(io: Io, dir: Io.Dir, path: []const u8) bool {
    return if (dir.statFile(io, path, .{})) |_| true else |_| false;
}

fn read(io: Io, dir: Io.Dir, a: Allocator, path: []const u8) ![]const u8 {
    return dir.readFileAlloc(io, path, a, .limited(1 << 16));
}

test "the sweep archives a deleted session's whole transcript group instead of deleting it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    tool_spill.resetForTest();
    const saved_grace = tool_spill.orphan_grace_ms;
    defer {
        tool_spill.orphan_grace_ms = saved_grace;
        tool_spill.resetForTest();
    }
    tool_spill.orphan_grace_ms = 0; // every orphan is old enough
    const d = tmp.dir;
    const S = ".graff/sessions/";

    // "gone": deleted session with two rotated generations, indexes, a
    // subagent dir, spilled artifacts and journals.
    try put(io, d, S ++ "gone.transcript.1.jsonl", "{\"g\":1}\n");
    try put(io, d, S ++ "gone.transcript.2.jsonl", "{\"g\":2}\n");
    try put(io, d, S ++ "gone.transcript.jsonl", "{\"g\":3}\n");
    try put(io, d, S ++ "gone.transcript.1.idx.jsonl", "{\"line\":1}\n");
    try put(io, d, S ++ "gone.transcript.idx.jsonl", "{\"line\":1}\n");
    try put(io, d, S ++ "gone.sub/sa-001-aa.transcript.jsonl", "{\"sub\":1}\n");
    try put(io, d, S ++ "gone/artifacts/tool-0.txt", "spilled");
    try put(io, d, S ++ "gone.session.json.journal", "j");
    // "kept": its session is saved. "now": the live session. "x.sub": a
    // session literally named that, whose artifact dir must not be taken.
    try put(io, d, S ++ "kept.session.json", "{}");
    try put(io, d, S ++ "kept.transcript.jsonl", "{}\n");
    try put(io, d, S ++ "now.transcript.jsonl", "{}\n");
    try put(io, d, S ++ "now.sub/sa-002-bb.transcript.jsonl", "{}\n");
    try put(io, d, S ++ "x.sub.session.json", "{}");
    try put(io, d, S ++ "x.sub/artifacts/tool-1.txt", "keep");
    // "dead" has a transcript, and a live session is literally named
    // "dead.sub": archiving "dead" must leave that session's dir alone.
    try put(io, d, S ++ "dead.transcript.jsonl", "{}\n");
    try put(io, d, S ++ "dead.sub.session.json", "{}");
    try put(io, d, S ++ "dead.sub/artifacts/tool-2.txt", "live");
    // An archive from an earlier run already holds a "gone": no replace.
    try put(io, d, S ++ "archive/gone.transcript.jsonl", "{\"earlier\":true}\n");

    tool_spill.sweepSessionsOnce(io, d, a, "now");

    // Nothing of "gone"'s transcript is left in place...
    for ([_][]const u8{ "gone.transcript.1.jsonl", "gone.transcript.2.jsonl", "gone.transcript.jsonl", "gone.transcript.1.idx.jsonl", "gone.transcript.idx.jsonl", "gone.sub" }) |f| {
        try testing.expect(!exists(io, d, try std.fmt.allocPrint(a, S ++ "{s}", .{f})));
    }
    // ...it moved, whole and byte-identical, under the next free archive name,
    // and the earlier archive of the same name is untouched.
    try testing.expectEqualStrings("{\"earlier\":true}\n", try read(io, d, a, S ++ "archive/gone.transcript.jsonl"));
    try testing.expectEqualStrings("{\"g\":1}\n", try read(io, d, a, S ++ "archive/gone~2.transcript.1.jsonl"));
    try testing.expectEqualStrings("{\"g\":2}\n", try read(io, d, a, S ++ "archive/gone~2.transcript.2.jsonl"));
    try testing.expectEqualStrings("{\"g\":3}\n", try read(io, d, a, S ++ "archive/gone~2.transcript.jsonl"));
    try testing.expect(exists(io, d, S ++ "archive/gone~2.transcript.1.idx.jsonl"));
    try testing.expect(exists(io, d, S ++ "archive/gone~2.transcript.idx.jsonl"));
    try testing.expectEqualStrings("{\"sub\":1}\n", try read(io, d, a, S ++ "archive/gone~2.sub/sa-001-aa.transcript.jsonl"));
    // Copies are still deleted: artifacts and journals.
    try testing.expect(!exists(io, d, S ++ "gone"));
    try testing.expect(!exists(io, d, S ++ "gone.session.json.journal"));
    // Live and saved sessions keep everything.
    try testing.expect(exists(io, d, S ++ "kept.transcript.jsonl"));
    try testing.expect(exists(io, d, S ++ "kept.session.json"));
    try testing.expect(exists(io, d, S ++ "now.transcript.jsonl"));
    try testing.expect(exists(io, d, S ++ "now.sub/sa-002-bb.transcript.jsonl"));
    try testing.expect(exists(io, d, S ++ "x.sub/artifacts/tool-1.txt"));
    try testing.expect(exists(io, d, S ++ "archive/dead.transcript.jsonl"));
    try testing.expect(exists(io, d, S ++ "dead.sub/artifacts/tool-2.txt"));

    // A second sweep finds nothing new to move, and never sweeps the archive.
    tool_spill.resetForTest();
    tool_spill.sweepSessionsOnce(io, d, a, "now");
    try testing.expect(exists(io, d, S ++ "archive/gone~2.transcript.jsonl"));
    try testing.expect(exists(io, d, S ++ "archive/gone.transcript.jsonl"));
}

test "the grace window keeps a young orphan's transcript where its writer expects it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    tool_spill.resetForTest();
    defer tool_spill.resetForTest();
    // Default grace (an hour): a second graff's first turn, before its session
    // file is saved, must not see its transcript moved away.
    try put(io, tmp.dir, ".graff/sessions/young.transcript.jsonl", "{}\n");
    tool_spill.sweepSessionsOnce(io, tmp.dir, arena_state.allocator(), "other");
    try testing.expect(exists(io, tmp.dir, ".graff/sessions/young.transcript.jsonl"));
    try testing.expect(!exists(io, tmp.dir, ".graff/sessions/archive"));
}

test "a rename refuses a target that already has transcript files" {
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
    try tmp.dir.createDirPath(io, ".graff/sessions");
    try tmp.dir.writeFile(io, .{ .sub_path = ".graff/sessions/old.transcript.jsonl", .data = "{\"a\":1}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".graff/sessions/old.transcript.1.jsonl", .data = "{\"a\":0}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".graff/sessions/taken.transcript.2.jsonl", .data = "{\"b\":1}\n" });
    try testing.expect(!transcript.rename(io, tmp.dir, a, "old", "taken"));
    try testing.expectEqual(@as(usize, 2), files.group(io, tmp.dir, a, ".graff/sessions", "old").len);
    try testing.expectEqualStrings("{\"b\":1}\n", try tmp.dir.readFileAlloc(io, ".graff/sessions/taken.transcript.2.jsonl", a, .limited(64)));
}
