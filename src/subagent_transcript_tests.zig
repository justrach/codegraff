//! subagent_transcript.zig (#441): a registered child's history is appended
//! under `<root>.sub/`, through the tool-batch checkpoint the agent loop
//! already calls, survives the child's own compaction, follows the root's
//! rename, and is never written for an agent nobody registered.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const Agent = @import("agent.zig").Agent;
const files = @import("transcript_files.zig");
const index = @import("transcript_index.zig");
const subs = @import("subagent_transcript.zig");
const tool_spill = @import("tool_spill.zig");
const transcript = @import("session_transcript.zig");
const turn_checkpoint = @import("turn_checkpoint.zig");
const expectAgrees = @import("transcript_index_tests.zig").expectAgrees;

const testing = std.testing;

fn msg(arena: Allocator, role: []const u8, text: []const u8) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(arena, "role", .{ .string = role });
    try o.put(arena, "content", .{ .string = text });
    return .{ .object = o };
}

fn child(arena: Allocator) Agent {
    var a: Agent = undefined;
    a.gpa = testing.allocator;
    a.io = testing.io;
    a.sub = true;
    a.session_name = "last"; // a child's own default; never where its transcript goes
    a.messages = std.json.Array.init(arena);
    a.provider.model = "child-model";
    a.agent_cwd = null;
    a.tracer = null;
    return a;
}

fn read(io: Io, dir: Io.Dir, a: Allocator, path: []const u8) ![]const u8 {
    return dir.readFileAlloc(io, path, a, .limited(1 << 20));
}

test "a subagent's history is written under its root session, through the tool-batch checkpoint" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var kid = child(a);
    subs.begin(&kid, tmp.dir, "root-session", "sa-001-0badf00d");
    defer subs.end(&kid);
    try testing.expectEqual(@as(usize, 1), subs.activeCount());

    const detail = "FAIL tests/api_test.py::test_login - AssertionError: 401 != 200";
    try kid.messages.append(try msg(a, "user", "run the api tests"));
    try kid.messages.append(try msg(a, "tool", detail));
    turn_checkpoint.beforeToolBatch(&kid); // what the agent loop calls

    // The child compacts its own history: the detail leaves memory...
    var fresh = std.json.Array.init(a);
    try fresh.append(try msg(a, "user", "[summary] api tests were failing"));
    kid.messages = fresh;
    try kid.messages.append(try msg(a, "assistant", "fixed the token check"));
    subs.end(&kid); // the run finished: final append, then forgotten
    try testing.expectEqual(@as(usize, 0), subs.activeCount());

    // ...but not the transcript, which holds every line exactly once.
    const p = try subs.transcriptPath(a, "root-session", "sa-001-0badf00d");
    try testing.expectEqualStrings(".graff/sessions/root-session.sub/sa-001-0badf00d.transcript.jsonl", p);
    const data = try read(io, tmp.dir, a, p);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, data, detail));
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, data, "\n"));
    const rows = try expectAgrees(io, tmp.dir, a, p, try index.pathFor(a, try subs.subDir(a, "root-session"), "sa-001-0badf00d", null));
    try testing.expectEqualStrings("child-model", rows[0].get("model").?.string);

    // Once forgotten, further checkpoints write nothing.
    try kid.messages.append(try msg(a, "assistant", "not recorded"));
    turn_checkpoint.beforeToolBatch(&kid);
    try testing.expect(std.mem.indexOf(u8, try read(io, tmp.dir, a, p), "not recorded") == null);
}

test "an unregistered sub agent writes nothing, and the root's path still skips subagents" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    transcript.resetForTest();
    tool_spill.resetForTest();
    defer transcript.resetForTest();
    defer tool_spill.resetForTest();

    // A title/recap-style helper agent: sub, but never registered.
    var helper = child(a);
    try helper.messages.append(try msg(a, "user", "summarize"));
    turn_checkpoint.beforeToolBatch(&helper);
    transcript.record(&helper, tmp.dir, "root-session");
    try testing.expect(tmp.dir.statFile(io, ".graff", .{}) == error.FileNotFound);

    // A name that could escape the sessions dir is refused at registration.
    subs.begin(&helper, tmp.dir, "../escape", "sa-002-x");
    subs.begin(&helper, tmp.dir, "root", "../x");
    try testing.expectEqual(@as(usize, 0), subs.activeCount());
}

test "the root's rename carries its running children's transcripts along" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    transcript.resetForTest();
    tool_spill.resetForTest();
    defer transcript.resetForTest();
    defer tool_spill.resetForTest();

    var kid = child(a);
    subs.begin(&kid, tmp.dir, "session-9", "sa-003-cafe");
    defer subs.end(&kid);
    try kid.messages.append(try msg(a, "user", "before the root was renamed"));
    subs.record(&kid);

    try testing.expect(transcript.rename(io, tmp.dir, a, "session-9", "named-root"));
    try kid.messages.append(try msg(a, "assistant", "after the root was renamed"));
    subs.record(&kid);

    try testing.expect(tmp.dir.statFile(io, ".graff/sessions/session-9.sub", .{}) == error.FileNotFound);
    const p = try subs.transcriptPath(a, "named-root", "sa-003-cafe");
    const data = try read(io, tmp.dir, a, p);
    try testing.expect(std.mem.indexOf(u8, data, "before the root was renamed") != null);
    try testing.expect(std.mem.indexOf(u8, data, "after the root was renamed") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, data, "\n"));
    _ = try expectAgrees(io, tmp.dir, a, p, try index.pathFor(a, try subs.subDir(a, "named-root"), "sa-003-cafe", null));
    // The sub dir is part of the root's group, so the rename refused nothing.
    try testing.expectEqual(@as(usize, 1), files.group(io, tmp.dir, a, ".graff/sessions", "named-root").len);
}
