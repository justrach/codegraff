//! The AI-title rename against the transcript (#441). The rename moves a
//! `session-<ts>` conversation to `<slug>` mid-session; anything a compaction
//! had already dropped from memory exists only in the transcript written under
//! the OLD name, so the rename has to carry that transcript along. Driven
//! through the real `session.renameSession` and the real save path, so the test
//! fails if either one stops doing it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const agent_mod = @import("agent.zig");
const provider_mod = @import("provider.zig");
const session = @import("session.zig");
const session_index = @import("session_index.zig");
const tool_spill = @import("tool_spill.zig");
const transcript = @import("session_transcript.zig");
const writer = @import("session_writer.zig");

const testing = std.testing;

fn msg(arena: Allocator, role: []const u8, text: []const u8) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(arena, "role", .{ .string = role });
    try o.put(arena, "content", .{ .string = text });
    return .{ .object = o };
}

/// Every byte this session's transcript holds, all generations, read from the
/// sessions dir by filename so the test does not depend on the writer's own
/// idea of which generations exist.
pub fn allTranscriptBytes(io: Io, dir: Io.Dir, arena: Allocator, sub_dir: []const u8, owner: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var d = dir.openDir(io, sub_dir, .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, owner)) continue;
        const rest = entry.name[owner.len..];
        if (!std.mem.startsWith(u8, rest, ".transcript.")) continue;
        if (std.mem.endsWith(u8, rest, ".idx.jsonl")) continue;
        const bytes = try d.readFileAlloc(io, entry.name, arena, .limited(1 << 20));
        try out.appendSlice(arena, bytes);
    }
    return out.items;
}

test "compact, then the AI-title rename: the pre-compaction history stays reachable under the new name" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // fchdir isolation is POSIX-only
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var orig_dir = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig_dir.close(io);
    defer _ = std.posix.system.fchdir(orig_dir.handle);
    if (std.posix.system.fchdir(tmp.dir.handle) != 0) return error.ChdirFailed;
    writer.resetForTest();
    defer writer.resetForTest();
    transcript.resetForTest();
    defer transcript.resetForTest();
    tool_spill.resetForTest();
    defer tool_spill.resetForTest();
    const saved_grace = tool_spill.orphan_grace_ms;
    defer tool_spill.orphan_grace_ms = saved_grace;

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var keys: provider_mod.Keys = .{ .values = @splat("k") };
    var root: agent_mod.Agent = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .client = &client,
        .provider = try keys.providerById("anthropic", "sonnet"),
        .messages = std.json.Array.init(arena),
        .sub = false,
        .label = "root",
        .out = null,
        .home = "home", // relative to the tmp cwd; no saves there
        .stored_keys_loaded = true,
    };
    defer root.tools_used.deinit(gpa);
    root.session_name = "session-1700000000000-1";

    // The exact wording a summary would paraphrase away.
    const detail = "ld: symbol(s) not found: _rename_probe_441";
    try root.messages.append(try msg(arena, "user", "build it"));
    try root.messages.append(try msg(arena, "tool", detail));
    try root.messages.append(try msg(arena, "assistant", "fixing the link order"));
    try root.messages.append(try msg(arena, "user", "and now?"));
    try session.saveSession(&root, arena, root.session_name);

    // compact()'s shape: [summary] ++ the recent tail. The detail is gone from
    // memory, and from the session file at the next save.
    const tail = root.messages.items[3];
    var fresh = std.json.Array.init(arena);
    try fresh.append(try msg(arena, "user", "[summary] we were fixing a link error"));
    try fresh.append(tail);
    root.messages = fresh;
    try session.saveSession(&root, arena, root.session_name);

    session.renameSession(&root, arena, "fix-the-link-error");
    session.flushSaves();
    try testing.expectEqualStrings("fix-the-link-error", root.session_name);

    // The next process's sweep, with no grace window: whatever the rename left
    // under the old name is treated as an orphan.
    tool_spill.resetForTest();
    tool_spill.orphan_grace_ms = 0;
    tool_spill.sweepSessionsOnce(io, Io.Dir.cwd(), arena, root.session_name);

    const now = try allTranscriptBytes(io, Io.Dir.cwd(), arena, session_index.sessions_dir, "fix-the-link-error");
    try testing.expect(std.mem.indexOf(u8, now, detail) != null);
    // Carried, not copied: one copy of each line, and only the summary was new.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, now, detail));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, now, "and now?"));
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, now, "\n"));
    // Nothing is left under the old name for a sweep to take.
    const old = try allTranscriptBytes(io, Io.Dir.cwd(), arena, session_index.sessions_dir, "session-1700000000000-1");
    try testing.expectEqual(@as(usize, 0), old.len);
}
