//! session_transcript.zig's tests (#441). They live here for the 600-line cap,
//! mirroring session_tests.zig and agent_overflow_tests.zig; the module they
//! cover is reached in production from session.queueSave, but nothing
//! references THIS file outside test_hooks.zig, which is what makes its tests
//! run at all (AGENTS.md).
//!
//! The cases that earn their keep: a rewrite of the history leaves every line
//! already on disk byte-identical and in place, a repeated autosave adds
//! nothing, a resume re-seeds from the file instead of re-appending, a subagent
//! writes nothing through the root's path, and the cap rotates past two
//! generations without overwriting either one.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const tool_spill = @import("tool_spill.zig");
const transcript = @import("session_transcript.zig");
const activePath = transcript.activePath;
const lineCount = transcript.lineCount;
const record = transcript.record;
const resetForTest = transcript.resetForTest;
const generationPath = transcript.generationPath;
const writer_mod = @import("transcript_writer.zig");
const transcriptPath = transcript.transcriptPath;
const transcript_ext = transcript.transcript_ext;

const testing = std.testing;

fn msg(arena: Allocator, role: []const u8, text: []const u8) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(arena, "role", .{ .string = role });
    try o.put(arena, "content", .{ .string = text });
    return .{ .object = o };
}

/// The fields `record` reads, and nothing else.
fn agentFor(gpa: Allocator, arena: Allocator, io: Io, name: []const u8) Agent {
    var root: Agent = undefined;
    root.gpa = gpa;
    root.io = io;
    root.sub = false;
    root.session_name = name;
    root.messages = std.json.Array.init(arena);
    root.provider.model = "test-model"; // stamped into the index rows
    root.tracer = null;
    return root;
}

/// Read a generation through the SAME builder the writer uses, so the test can
/// never disagree with the code about where the file is — and so no separator
/// is ever written by hand here (session_index.zig's invariant).
fn readGen(dir: Io.Dir, gpa: Allocator, arena: Allocator, name: []const u8, rotated: bool) ![]u8 {
    return readNth(dir, gpa, arena, name, if (rotated) 1 else null);
}

/// Generation `n` (1 = oldest), or the live file for null.
fn readNth(dir: Io.Dir, gpa: Allocator, arena: Allocator, name: []const u8, n: ?u32) ![]u8 {
    const rel = if (n) |k| try generationPath(arena, name, k) else try transcriptPath(arena, name);
    return dir.readFileAlloc(testing.io, rel, gpa, .limited(1 << 20));
}

/// Lines are '\n'-terminated by construction. The '\r' check is the guard: a
/// writer that ever picked up a platform line ending would break the digests
/// silently (every line would stop matching and the history would be
/// re-appended), so make it a hard failure here instead.
fn countLines(data: []const u8) !usize {
    try testing.expect(std.mem.indexOfScalar(u8, data, '\r') == null);
    return std.mem.count(u8, data, "\n");
}

/// `activePath` asserted portably: it is the path of a file that really exists,
/// and its basename is the one we expect. Matching a '/'-joined literal would
/// pass today (the builder is forward-slashed on every platform, deliberately)
/// but it asserts the separator rather than the behaviour — ee28d8c's lesson.
fn expectActive(root: *Agent, arena: Allocator, dir: Io.Dir, name: []const u8) !void {
    const p = activePath(root, arena) orelse return error.TestUnexpectedResult;
    const want = try std.fmt.allocPrint(arena, "{s}{s}", .{ name, transcript_ext });
    try testing.expectEqualStrings(want, std.fs.path.basename(p));
    _ = try dir.statFile(testing.io, p, .{}); // the cited file is really there
}

test "one line per message, however many times the autosave runs (#441)" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    resetForTest();
    tool_spill.resetForTest();
    defer resetForTest();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root = agentFor(gpa, a, io, "s");
    try root.messages.append(try msg(a, "user", "why did the build fail?"));
    record(&root, tmp.dir, "s");
    // The autosave runs again over an unchanged history: no second line.
    record(&root, tmp.dir, "s");
    record(&root, tmp.dir, "s");
    const one = try readGen(tmp.dir, gpa, a, "s", false);
    defer gpa.free(one);
    try testing.expectEqual(@as(usize, 1), try countLines(one));
    try testing.expect(std.mem.indexOf(u8, one, "why did the build fail?") != null);

    // A new turn adds exactly its own lines.
    try root.messages.append(try msg(a, "assistant", "error: undefined symbol GRAFF_441"));
    record(&root, tmp.dir, "s");
    record(&root, tmp.dir, "s");
    const two = try readGen(tmp.dir, gpa, a, "s", false);
    defer gpa.free(two);
    try testing.expectEqual(@as(usize, 2), try countLines(two));
    // Append-only at the byte level: the first line is untouched where it was.
    try testing.expect(std.mem.startsWith(u8, two, one));

    // A genuine repeat is a real message, not a duplicate: forward-only
    // matching must not swallow it.
    try root.messages.append(try msg(a, "user", "why did the build fail?"));
    record(&root, tmp.dir, "s");
    const three = try readGen(tmp.dir, gpa, a, "s", false);
    defer gpa.free(three);
    try testing.expectEqual(@as(usize, 3), try countLines(three));
}

test "compaction discards the history; the transcript still has it (#441)" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    resetForTest();
    tool_spill.resetForTest();
    defer resetForTest();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root = agentFor(gpa, a, io, "c");
    // The exact wording that a summary would paraphrase away.
    const detail = "ld: symbol(s) not found for architecture arm64: _graff_441_probe";
    try root.messages.append(try msg(a, "user", "build it"));
    try root.messages.append(try msg(a, "tool", detail));
    try root.messages.append(try msg(a, "assistant", "fixing the link order"));
    try root.messages.append(try msg(a, "user", "and now?"));
    record(&root, tmp.dir, "c");
    const before = try readGen(tmp.dir, gpa, a, "c", false);
    defer gpa.free(before);
    try testing.expectEqual(@as(usize, 4), try countLines(before));

    // compact()'s shape: a fresh array of [handoff summary] ++ the recent
    // suffix verbatim. The detail is now unreachable from `messages` — the very
    // next autosave rewrites the session file without it.
    const tail = root.messages.items[3];
    var fresh = std.json.Array.init(a);
    try fresh.append(try msg(a, "user", "[summary] we were fixing a link error"));
    try fresh.append(tail);
    root.messages = fresh;
    record(&root, tmp.dir, "c");

    const after = try readGen(tmp.dir, gpa, a, "c", false);
    defer gpa.free(after);
    // (a) every earlier line survived, byte for byte, in place
    try testing.expect(std.mem.startsWith(u8, after, before));
    // (b) the discarded detail is still greppable
    try testing.expect(std.mem.indexOf(u8, after, detail) != null);
    // (c) only the summary was added — the verbatim tail is not duplicated
    try testing.expectEqual(@as(usize, 5), try countLines(after));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, after, "and now?"));
    try testing.expect(std.mem.indexOf(u8, after, "[summary] we were fixing") != null);

    // And the turn after the compaction keeps appending normally.
    try root.messages.append(try msg(a, "assistant", "linked clean"));
    record(&root, tmp.dir, "c");
    const later = try readGen(tmp.dir, gpa, a, "c", false);
    defer gpa.free(later);
    try testing.expectEqual(@as(usize, 6), try countLines(later));
    try testing.expect(std.mem.startsWith(u8, later, after));
}

test "a resumed session does not re-append its restored history (#441)" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    resetForTest();
    tool_spill.resetForTest();
    defer resetForTest();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root = agentFor(gpa, a, io, "r");
    try root.messages.append(try msg(a, "user", "first"));
    try root.messages.append(try msg(a, "assistant", "second"));
    record(&root, tmp.dir, "r");

    // A new process resumes "r": same history, no in-memory state at all. The
    // digests are re-seeded from the file, so nothing is written twice.
    resetForTest();
    record(&root, tmp.dir, "r");
    const data = try readGen(tmp.dir, gpa, a, "r", false);
    defer gpa.free(data);
    try testing.expectEqual(@as(usize, 2), try countLines(data));
    try testing.expectEqual(@as(usize, 2), lineCount());
    // The accessor #411 uses answers for the attached session only.
    try expectActive(&root, a, tmp.dir, "r");
    root.session_name = "somewhere-else";
    try testing.expect(activePath(&root, a) == null);
}

test "a subagent writes no transcript (#441)" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    resetForTest();
    tool_spill.resetForTest();
    defer resetForTest();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root = agentFor(gpa, a, io, "sub-session");
    root.sub = true;
    try root.messages.append(try msg(a, "user", "delegated mandate"));
    record(&root, tmp.dir, "sub-session");
    try testing.expectError(error.FileNotFound, readGen(tmp.dir, gpa, a, "sub-session", false));
    try testing.expect(activePath(&root, a) == null);

    // A name that could escape the sessions dir writes nothing either.
    root.sub = false;
    record(&root, tmp.dir, "../escape");
    try testing.expectEqual(@as(usize, 0), lineCount());
}

test "the size cap rotates into numbered generations and never overwrites one (#441)" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    resetForTest();
    tool_spill.resetForTest();
    const saved_cap = writer_mod.cap_bytes;
    defer {
        writer_mod.cap_bytes = saved_cap;
        resetForTest();
    }
    writer_mod.cap_bytes = 400;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root = agentFor(gpa, a, io, "rot");
    try root.messages.append(try msg(a, "user", "the oldest thing said, worth keeping"));
    record(&root, tmp.dir, "rot");
    const first = try readGen(tmp.dir, gpa, a, "rot", false);
    defer gpa.free(first);

    // Enough turns for at least three rotations.
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        try root.messages.append(try msg(a, "assistant", "0123456789012345678901234567890123456789"));
        record(&root, tmp.dir, "rot");
    }

    // Generation 1 is the FIRST live file, renamed aside unchanged — nothing
    // was read, trimmed and written back — and it still holds the oldest line.
    const gen1 = try readNth(tmp.dir, gpa, a, "rot", 1);
    defer gpa.free(gen1);
    try testing.expect(std.mem.startsWith(u8, gen1, first));
    try testing.expect(std.mem.indexOf(u8, gen1, "the oldest thing said") != null);

    // Every generation is still on disk: 1, 2, 3, ... with no gap, each within
    // the cap and holding whole lines, and the lines across all of them are
    // exactly the 41 messages that entered the history, each once.
    var total_lines: usize = 0;
    var gens: u32 = 0;
    var n: u32 = 1;
    while (true) : (n += 1) {
        const data = readNth(tmp.dir, gpa, a, "rot", n) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
        defer gpa.free(data);
        try testing.expect(data.len > 0 and data.len <= writer_mod.cap_bytes);
        try testing.expect(std.mem.endsWith(u8, data, "\n"));
        total_lines += try countLines(data);
        gens += 1;
    }
    try testing.expect(gens >= 3);
    const live = try readGen(tmp.dir, gpa, a, "rot", false);
    defer gpa.free(live);
    try testing.expect(live.len > 0 and live.len <= writer_mod.cap_bytes);
    total_lines += try countLines(live);
    try testing.expectEqual(@as(usize, 41), total_lines);
    try testing.expectEqual(@as(usize, 41), lineCount());

    // The handoff note's view: every rotated generation, oldest first.
    const older = transcript.olderPaths(&root, a);
    try testing.expectEqual(@as(usize, gens), older.len);
    try testing.expectEqualStrings(try generationPath(a, "rot", 1), older[0]);

    // A fresh process (state reset) rotates on past what is there rather than
    // over generation 1 — the old single-slot rotation replaced it here.
    resetForTest();
    while (i < 50) : (i += 1) {
        try root.messages.append(try msg(a, "assistant", "9876543210987654321098765432109876543210"));
        record(&root, tmp.dir, "rot");
    }
    const gen1_again = try readNth(tmp.dir, gpa, a, "rot", 1);
    defer gpa.free(gen1_again);
    try testing.expectEqualStrings(gen1, gen1_again);
    try testing.expect(transcript.olderPaths(&root, a).len > gens);
}

test "recoverCrashTailSuffix: replays uncommitted beforeToolBatch suffix onto stale checkpoint and synthesizes crash results" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    resetForTest();
    tool_spill.resetForTest();
    defer resetForTest();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Turn 1 completed and saved in .session.json + .transcript.jsonl.
    var root = agentFor(gpa, a, io, "tardigrade");
    try root.messages.append(try msg(a, "user", "turn 1 prompt"));
    try root.messages.append(try msg(a, "assistant", "turn 1 answer"));
    record(&root, tmp.dir, "tardigrade");

    // Snapshot what .session.json holds before Turn 2 crashes during runTools.
    var saved_checkpoint = std.json.Array.init(a);
    for (root.messages.items) |m| try saved_checkpoint.append(m);

    // Turn 2 starts: user prompt + assistant tool-call proposal flushed by beforeToolBatch.
    try root.messages.append(try msg(a, "user", "read api.py and run tests"));
    const tool_call_msg = try std.json.parseFromSliceLeaky(Value, a,
        \\{"role":"assistant","content":null,"tool_calls":[
        \\  {"id":"call_ro","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"api.py\"}"}},
        \\  {"id":"call_sh","type":"function","function":{"name":"bash","arguments":"{\"command\":\"pytest\"}"}}
        \\]}
    , .{});
    try root.messages.append(tool_call_msg);
    record(&root, tmp.dir, "tardigrade");

    // Process crashes before afterToolBatch updates .session.json!
    // On resume, recoverCrashTailSuffix replays the uncommitted suffix onto saved_checkpoint.
    try testing.expectEqual(transcript.RecoverOutcome.recovered, transcript.recoverCrashTailSuffix(io, tmp.dir, a, "tardigrade", &saved_checkpoint));
    try testing.expectEqual(@as(usize, 4), saved_checkpoint.items.len);

    // And history_wire.prepare synthesizes TOOL_INTERRUPTED_READONLY for read_file and TOOL_OUTCOME_UNKNOWN for bash.
    const history_wire = @import("history_wire.zig");
    try testing.expectEqual(history_wire.Gaps{ .reads = 1, .effects = 1 }, history_wire.prepareWithGaps(a, .openai, &saved_checkpoint));
    try testing.expectEqual(history_wire.Gaps{}, history_wire.prepareWithGaps(a, .openai, &saved_checkpoint));
    try testing.expectEqual(@as(usize, 6), saved_checkpoint.items.len);
    try testing.expectEqualStrings(history_wire.tool_interrupted_readonly, saved_checkpoint.items[4].object.get("content").?.string);
    try testing.expectEqualStrings(history_wire.tool_outcome_unknown, saved_checkpoint.items[5].object.get("content").?.string);
}

const recovery = @import("session_recovery.zig");
const receipt = @import("acp_receipts.zig");
const main = @import("main.zig");
const chat_path = ".graff/sessions/chat.session.json";

fn resumed(a: Allocator, out: *Io.Writer) Agent {
    return .{
        .gpa = testing.allocator,
        .arena = a,
        .io = testing.io,
        .client = undefined,
        .provider = .{ .id = "test", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "test", .context = 100_000 },
        .messages = .init(a),
        .sub = false,
        .label = "test",
        .out = out,
        .session_name = "chat",
    };
}

test "session recovery: repaired gaps produce one private terminal notice and do not consume the model reminder" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const prior_json = main.json_mode;
    const prior_unattended = main.unattended;
    defer main.json_mode = prior_json;
    defer main.unattended = prior_unattended;
    main.json_mode = false;
    main.unattended = false;
    var output: Io.Writer.Allocating = .init(a);
    var root = resumed(a, &output.writer);
    root.messages = (try std.json.parseFromSliceLeaky(Value, a,
        \\[{"role":"assistant","tool_calls":[{"id":"private-id","type":"function","function":{"name":"bash","arguments":"private command"}},{"id":"two","type":"function","function":{"name":"read_file","arguments":"{}"}}]}]
    , .{})).array;
    const wire = @import("history_wire.zig");
    root.health.gaps = wire.prepareWithGaps(a, .openai, &root.messages);
    recovery.loaded(&root, tmp.dir, chat_path, true, false);
    try root.messages.append(try @import("session_wake.zig").message(a, "job finished"));
    root.health.gaps.notice = recovery.beginTurn(&root);
    try testing.expectEqual(0, output.written().len);
    try root.messages.append(try msg(a, "user", "private prompt"));
    const n = root.messages.items.len;
    try testing.expect(recovery.beginTurn(&root) == null);
    try testing.expect(recovery.beginTurn(&root) == null);
    const line = output.written();
    try testing.expectEqual(1, std.mem.count(u8, line, "Session recovery:"));
    try testing.expect(std.mem.indexOf(u8, line, "Interrupted reads: 1") != null);
    try testing.expect(std.mem.indexOf(u8, line, "Unknown action outcomes: 1") != null);
    try testing.expect(std.mem.indexOf(u8, line, "Check files, jobs and external state") != null);
    try testing.expect(std.mem.indexOf(u8, line, "private") == null);
    try testing.expectEqual(n, root.messages.items.len);
    try testing.expectEqual(wire.Gaps{ .reads = 1, .effects = 1 }, root.health.gaps);
    root.health.gaps = wire.prepareWithGaps(a, .openai, &root.messages);
    recovery.loaded(&root, tmp.dir, chat_path, true, false);
    try testing.expect(root.health.gaps.notice == null);
}

test "session recovery: ACP v1 and v2 surface an interrupted checkpoint outside the JSON event stream" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var j = try receipt.testing.openOwnedAt(testing.allocator, testing.io, tmp.dir, "chat");
        defer j.deinit();
        try testing.expect(try j.put("private-id", "private-turn", "private text", .submitted));
        try j.checkpoint(&.{"private-extension"});
    }
    const prior_json = main.json_mode;
    main.json_mode = true;
    defer main.json_mode = prior_json;
    const v2 = @import("acp_v2.zig");
    const prior_gate = v2.gate;
    defer v2.gate = prior_gate;
    defer v2.negotiate(null, 0);
    v2.gate = true;
    const params = try std.json.parseFromSliceLeaky(Value, a, "{\"protocolVersion\":2}", .{});
    for ([_]bool{ false, true }) |draft| {
        v2.negotiate(if (draft) params else null, 0);
        var events: Io.Writer.Allocating = .init(a);
        var out: Io.Writer.Allocating = .init(a);
        var lock: Io.Mutex = .init;
        var inbox: @import("acp_inbox.zig").Inbox = .{ .gpa = testing.allocator, .io = testing.io, .reader = undefined, .live_session = "chat", .out = &out.writer, .output_lock = &lock };
        var root = resumed(a, &events.writer);
        root.steer_inbox = &inbox;
        recovery.loaded(&root, tmp.dir, chat_path, true, false);
        try root.messages.append(try msg(a, "user", "private prompt"));
        try testing.expect(recovery.beginTurn(&root) == null);
        try testing.expect(recovery.beginTurn(&root) == null);
        try testing.expectEqual(0, events.written().len);
        try testing.expectEqual(1, root.messages.items.len);
        const body = out.written();
        try testing.expect(std.mem.indexOf(u8, body, "private") == null);
        try testing.expect(std.mem.indexOf(u8, body, "possible side effects") != null);
        const frame = try std.json.parseFromSliceLeaky(Value, a, body, .{});
        const update = frame.object.get("params").?.object.get("update").?;
        try testing.expectEqualStrings(if (draft) "notice" else "agent_message_chunk", update.object.get("sessionUpdate").?.string);
    }
}

test "session recovery: machine output, foreign sessions and dismissed checkpoints stay quiet" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var j = try receipt.testing.openOwnedAt(testing.allocator, testing.io, tmp.dir, "chat");
        defer j.deinit();
        try testing.expect(try j.put("id", "turn", "private", .submitted));
    }
    var out: Io.Writer.Allocating = .init(a);
    var root = resumed(a, &out.writer);
    try root.messages.append(try msg(a, "user", "prompt"));
    recovery.loaded(&root, tmp.dir, chat_path, false, false);
    try testing.expect(root.health.gaps.notice == null);
    recovery.loaded(&root, tmp.dir, chat_path, true, true);
    try testing.expect(root.health.gaps.notice == null);
    recovery.loaded(&root, tmp.dir, chat_path, true, false);
    try testing.expect(root.health.gaps.notice != null);
    recovery.dismissed(&root);
    try testing.expect(root.health.gaps.notice == null);
    const prior_json = main.json_mode;
    const prior_unattended = main.unattended;
    defer main.json_mode = prior_json;
    defer main.unattended = prior_unattended;
    for (0..3) |i| {
        main.json_mode = i == 0;
        main.unattended = i == 1;
        root.health.gaps = .{ .reads = 1 };
        recovery.loaded(&root, tmp.dir, chat_path, true, false);
        if (i == 2) root.session_name = "different";
        try testing.expect(recovery.beginTurn(&root) == null);
        try testing.expect(root.health.gaps.notice == null);
    }
    try testing.expectEqual(0, out.written().len);
}
