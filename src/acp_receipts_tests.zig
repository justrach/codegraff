const std = @import("std");
const builtin = @import("builtin");
const t = std.testing;
const io = t.io;
const a = t.allocator;
const receipts = @import("acp_receipts.zig");
const openAt = receipts.testing.openAt;
const path = ".graff/sessions/chat/acp/receipts.bin";

fn read(dir: std.Io.Dir) ![]u8 {
    return dir.readFileAlloc(io, path, a, .limited(4096));
}

test "ACP receipts own input and deduplicate across turns and restart, never by text alone" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const prompt = " verbatim\nλ\x00";
    {
        var j = try openAt(a, io, tmp.dir, "chat");
        defer j.deinit();
        var id = "one".*;
        var turn = "first".*;
        var text = prompt.*;
        try t.expect(try j.put(&id, &turn, &text, .queued));
        @memset(&id, 'x');
        @memset(&turn, 'y');
        @memset(&text, 'z');
        try t.expect(!try j.put("one", "later", prompt, .submitted));
        try t.expectError(error.MessageConflict, j.put("one", "later", "changed", .queued));
        try t.expectEqual(.queued, j.rows()[0].state);
        try t.expect(try j.put("two", "first", prompt, .queued));
        try j.set("one", .submitted);
        try j.set("two", .interrupted);
        try t.expect(try j.put("three", "other", "pending", .uncertain));
        try t.expectError(error.UnknownMessage, j.set("missing", .answered));
    }
    var restored = try openAt(a, io, tmp.dir, "chat");
    defer restored.deinit();
    try t.expect(!try restored.put("one", "next", prompt, .queued));
    const rows = restored.rows();
    try t.expectEqual(3, rows.len);
    try t.expectEqualStrings("one", rows[0].id);
    try t.expectEqualStrings("first", rows[0].turn);
    try t.expectEqualStrings(prompt, rows[0].text);
    try t.expectEqual(.submitted, rows[0].state);
    try t.expectEqual(.interrupted, rows[1].state);
    try t.expectEqual(.uncertain, rows[2].state);
    var other = try openAt(a, io, tmp.dir, "other");
    defer other.deinit();
    try t.expect(try other.put("one", "first", "different", .queued));
}

test "ACP receipts scrub answered text but remember its identity on disk" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const prompt = "the private body of the answered message";
    {
        var j = try openAt(a, io, tmp.dir, "chat");
        defer j.deinit();
        try t.expect(try j.put("a", "t", prompt, .queued));
        try j.set("a", .answered);
        try t.expectEqualStrings("", j.rows()[0].text);
        try t.expect(try j.put("b", "t", prompt, .answered));
    }
    const bytes = try read(tmp.dir);
    defer a.free(bytes);
    try t.expect(std.mem.indexOf(u8, bytes, prompt) == null);
    if (builtin.os.tag != .windows) {
        try t.expectEqual(0o600, (try tmp.dir.statFile(io, path, .{})).permissions.toMode() & 0o777);
        try t.expectEqual(0o700, (try tmp.dir.statFile(io, ".graff/sessions/chat/acp", .{})).permissions.toMode() & 0o777);
    }
    var restored = try openAt(a, io, tmp.dir, "chat");
    defer restored.deinit();
    for ([_][]const u8{ "a", "b" }) |id| {
        try t.expect(!try restored.put(id, "t2", prompt, .queued));
        try t.expectError(error.MessageConflict, restored.put(id, "t2", "", .queued));
        try t.expectError(error.MessageAlreadyAnswered, restored.set(id, .queued));
    }
}

test "ACP receipts reject truncated, corrupted and wrong-session snapshots without rewriting" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var j = try openAt(a, io, tmp.dir, "chat");
    defer j.deinit();
    try t.expect(try j.put("a", "t", "payload", .queued));
    const bytes = try read(tmp.dir);
    defer a.free(bytes);
    var other = try openAt(a, io, tmp.dir, "other");
    defer other.deinit();
    try other.dir.writeFile(io, .{ .sub_path = "receipts.bin", .data = bytes, .flags = .{ .permissions = @import("credential_store.zig").private_file } });
    try t.expectError(error.BadReceiptJournal, openAt(a, io, tmp.dir, "other"));
    bytes[std.mem.indexOf(u8, bytes, "payload").?] = 'X';
    for ([_][]const u8{ "", "{}", bytes[0 .. bytes.len - 1], bytes }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = bad });
        try t.expectError(error.BadReceiptJournal, openAt(a, io, tmp.dir, "chat"));
        const kept = try read(tmp.dir);
        defer a.free(kept);
        try t.expectEqualSlices(u8, bad, kept);
    }
}

test "ACP receipts reject duplicate IDs and invalid frame lengths even with a valid checksum" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var j = try openAt(a, io, tmp.dir, "chat");
    defer j.deinit();
    try t.expect(try j.put("id-1", "turn", "one", .queued));
    try t.expect(try j.put("id-2", "turn", "two", .queued));
    const bytes = try read(tmp.dir);
    defer a.free(bytes);
    const Sha = std.crypto.hash.sha2.Sha256;
    const body = bytes[0 .. bytes.len - Sha.digest_length];
    const second = std.mem.indexOf(u8, body, "id-2").?;
    for (0..2) |i| {
        if (i == 0) {
            bytes[second + 3] = '1';
        } else {
            bytes[second + 3] = '2';
            // The four bytes preceding the payload digest are its length.
            @memset(bytes[second - Sha.digest_length - 4 .. second - Sha.digest_length], 0xff);
        }
        var sha = Sha.init(.{});
        sha.update(&j.session);
        sha.update(body);
        @memcpy(bytes[body.len..], &sha.finalResult());
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        try t.expectError(error.BadReceiptJournal, openAt(a, io, tmp.dir, "chat"));
    }
}

test "ACP receipts reject invalid names and messages and fail closed when full" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", ".", "..", "../escape", "a/b", "a\\b", "c:stream", "bad\x00id" }) |sid|
        try t.expectError(error.InvalidSessionName, openAt(a, io, tmp.dir, sid));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, ".graff", .{}));
    var j = try openAt(a, io, tmp.dir, "chat");
    defer j.deinit();
    try t.expectError(error.InvalidReceipt, j.put("", "t", "body", .queued));
    try t.expectError(error.InvalidReceipt, j.put("a", "t", "\xff", .queued));
    try t.expect(try j.put("a", "t", "original", .queued));
    const big = try a.alloc(u8, 8 * 1024 * 1024);
    defer a.free(big);
    @memset(big, 'x');
    try t.expectError(error.ReceiptJournalFull, j.put("b", "t", big, .queued));
    try t.expectEqual(1, j.rows().len);
    try j.set("a", .answered);
    try t.expect(!try j.put("a", "t", "original", .submitted));
}

test "ACP receipts do not clobber a replaced snapshot or retain failed put and set mutations" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var first = try openAt(a, io, tmp.dir, "chat");
    defer first.deinit();
    try t.expect(try first.put("a", "t", "original", .queued));
    var stale = try openAt(a, io, tmp.dir, "chat");
    defer stale.deinit();
    try first.set("a", .submitted);
    try t.expectError(error.ReceiptJournalChanged, stale.set("a", .answered));
    try t.expectError(error.ReceiptJournalChanged, stale.put("b", "t", "later", .queued));
    try t.expectEqual(1, stale.rows().len);
    try t.expectEqual(.queued, stale.rows()[0].state);
    try t.expectEqualStrings("original", stale.rows()[0].text);
    var current = try openAt(a, io, tmp.dir, "chat");
    defer current.deinit();
    try t.expectEqual(1, current.rows().len);
    try t.expectEqual(.submitted, current.rows()[0].state);
}

test "ACP receipts persist tool uncertainty beyond the preview and never replay discarded input" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var j = try openAt(a, io, tmp.dir, "chat");
        defer j.deinit();
        try t.expect(try j.put("id", "t", "private", .submitted));
        try j.checkpoint(&.{ "bash", "read_file" });
        try t.expectError(error.InvalidToolBatch, j.checkpoint(null));
        j.staged.stage(&.{ .{ .text = "", .is_error = true, .not_started = true }, .{ .text = "", .is_error = false } });
        try j.checkpoint(null);
        try t.expectEqual(.not_started, j.ledger.?.states[0]);
        var names: [65][]const u8 = @splat("read_file");
        names[0] = "private-custom-tool";
        try j.checkpoint(&names);
        try t.expectError(error.InvalidToolBatch, j.checkpoint(&.{"bash"}));
        try t.expect(try j.put("later", "t", "follow", .queued));
    }
    {
        var j = try openAt(a, io, tmp.dir, "chat");
        defer j.deinit();
        try t.expect(j.interrupted() and j.reviewRequired());
        const view = try j.ledger.?.view(a, j.ledger.?.updated + 80);
        defer a.free(view.recent);
        try t.expectEqual(2, view.resultsSaved);
        try t.expectEqual(65, view.unconfirmed);
        try t.expectEqual(1, view.possibleEffects);
        try t.expectEqual(80, view.ageMs);
        try t.expectEqual(64, view.recent.len);
        try t.expectError(error.StaleTurn, j.discard("old"));
        try j.discard("t");
    }
    var restored = try openAt(a, io, tmp.dir, "chat");
    defer restored.deinit();
    try t.expectEqual(.discarded, restored.outcome);
    try t.expect(!try restored.put("id", "t2", "private", .queued));
    const bytes = try read(tmp.dir);
    defer a.free(bytes);
    try t.expect(std.mem.indexOf(u8, bytes, "private") == null);
    try t.expect(try restored.put("third", "t2", "next", .queued));
    try restored.checkpoint(&.{"read_file"});
    try t.expect(!restored.reviewRequired());
    try t.expectEqual(0, restored.ledger.?.saved);
}

test "ACP receipts refuse symlinks and insecure files" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.symLink(io, "outside", ".graff", .{ .is_directory = true });
    if (openAt(a, io, tmp.dir, "chat")) |opened| {
        var j = opened;
        j.deinit();
        return error.FollowedSymlink;
    } else |_| {}
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/sessions", .{}));
    try tmp.dir.deleteFile(io, ".graff");
    var j = try openAt(a, io, tmp.dir, "chat");
    defer j.deinit();
    try t.expect(try j.put("id", "t", "payload", .queued));
    try tmp.dir.setFilePermissions(io, path, .fromMode(0o644), .{});
    try t.expectError(error.InsecurePermissions, openAt(a, io, tmp.dir, "chat"));
    try tmp.dir.deleteFile(io, path);
    try j.dir.symLink(io, "outside", "receipts.bin", .{});
    try t.expectError(error.UnsafeReceiptFile, j.set("id", .answered));
    try t.expectError(error.UnsafeReceiptFile, openAt(a, io, tmp.dir, "chat"));
    try t.expectError(error.FileNotFound, j.dir.statFile(io, "outside", .{}));
}

test "session recovery: receipt probe never creates state, reports live work or replays prompts" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const peek = receipts.recovery;
    try t.expectEqual(.none, peek(a, io, tmp.dir, "chat"));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, ".graff", .{}));
    {
        var j = try receipts.testing.openOwnedAt(a, io, tmp.dir, "chat");
        defer j.deinit();
        try t.expect(try j.put("id", "turn", "private text", .submitted));
        try j.checkpoint(&.{ "read_file", "private-extension" });
        try t.expectEqual(.none, peek(a, io, tmp.dir, "chat"));
    }
    const original = try read(tmp.dir);
    defer a.free(original);
    try t.expectEqual(.review, peek(a, io, tmp.dir, "chat"));
    try t.expectEqual(.none, peek(a, io, tmp.dir, "other"));
    const kept = try read(tmp.dir);
    defer a.free(kept);
    try t.expectEqualSlices(u8, original, kept);
    {
        var j = try receipts.testing.openOwnedAt(a, io, tmp.dir, "chat");
        defer j.deinit();
        try j.discard("turn");
    }
    try t.expectEqual(.none, peek(a, io, tmp.dir, "chat"));
    {
        var j = try receipts.testing.openOwnedAt(a, io, tmp.dir, "chat");
        defer j.deinit();
        try t.expect(try j.put("next", "again", "private", .submitted));
        try j.checkpoint(&.{"read_file"});
    }
    try t.expectEqual(.interrupted, peek(a, io, tmp.dir, "chat"));
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "corrupt" });
    try t.expectEqual(.none, peek(a, io, tmp.dir, "chat"));
}

fn allocationFailure(alloc: std.mem.Allocator) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var j = try openAt(alloc, io, tmp.dir, "chat");
    defer j.deinit();
    try t.expect(try j.put("a", "first", "one", .queued));
    try t.expect(try j.put("b", "second", "two", .queued));
    try j.set("a", .answered);
    var restored = try openAt(alloc, io, tmp.dir, "chat");
    defer restored.deinit();
    try t.expectEqual(2, restored.rows().len);
}

test "ACP receipts release partially constructed rows on every allocation failure" {
    try t.checkAllAllocationFailures(a, allocationFailure, .{});
}
