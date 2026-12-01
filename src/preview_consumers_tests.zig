//! The preview-consumer contract vectors and the recorded-zero grace
//! (#941, ADR 0379), run against the reader and the guard's decision.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const preview = @import("preview_consumers.zig");
const guard = @import("job_browser_guard.zig");

const base_ms: i64 = 1_800_000_000_000;
const grace: u64 = preview.grace_ms;

fn parse(arena: Allocator, text: []const u8) !preview.Snapshot {
    const raw = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    return .{ .counts = raw.object, .modified_ms = base_ms };
}

/// Writes `text` where the app writes it and reads it back through `read`.
fn roundTrip(io: Io, arena: Allocator, tmp: std.testing.TmpDir, home: []const u8, text: []const u8) !preview.Snapshot {
    try tmp.dir.writeFile(io, .{ .sub_path = preview.rel_path, .data = text });
    return preview.read(io, arena, home) orelse error.Unreadable;
}

fn listenerOn(arena: Allocator, port: u16) ![]const u8 {
    return std.fmt.allocPrint(arena, "127.0.0.1:{d}", .{port});
}

// The app's writer runs the same file (justrach/nanoharness
// apps/nano/src/preview_consumers_vectors.json); keep the copies identical.
test "preview consumer vectors: reader files decide only on an explicit zero" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const vectors = try std.json.parseFromSliceLeaky(std.json.Value, arena, @embedFile("preview_consumers_vectors.json"), .{});
    const semantics = vectors.object.get("semantics").?.object;
    try testing.expectEqualStrings(preview.rel_path, semantics.get("file").?.string["$HOME/".len..]);
    try testing.expectEqualStrings(preview.meta_key, semantics.get("meta_key").?.string);
    try testing.expectEqual(preview.zero_ttl_ms, semantics.get("zero_ttl_ms").?.integer);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, ".codegraff");
    const cases = vectors.object.get("reader").?.array.items;
    try testing.expect(cases.len >= 7);
    for (cases) |case| {
        const text = case.object.get("file").?.string;
        errdefer std.debug.print("reader vector failed: {s}\n", .{text});
        const snapshot = try roundTrip(io, arena, tmp, home, text);
        const port: u16 = @intCast(case.object.get("port").?.integer);
        const stop = case.object.get("stop").?.bool;
        try testing.expectEqualStrings(case.object.get("kind").?.string, @tagName(snapshot.kindOf(port)));
        // The writer's own `harness` record is never read as a port.
        try testing.expectEqual(stop, snapshot.hasExplicitZero());
        const listeners = try listenerOn(arena, port);
        try testing.expectEqual(stop, snapshot.allListenersEmpty(listeners));
        // A file with the writer's zero time stops through the recorded
        // zero; a flat file only through a refreshing publisher's mtime.
        const recorded = guard.previewZero(snapshot, listeners, false, 0, base_ms + preview.zero_ttl_ms);
        if (recorded != null) try testing.expect(stop);
        if (stop and std.mem.indexOf(u8, text, "\"zeros\":{\"") != null) try testing.expect(recorded != null);
        // Pinned or unverifiable jobs stay, whatever the file says.
        try testing.expect(guard.previewZero(snapshot, listeners, true, 0, base_ms + 1) == null);
        try testing.expect(guard.previewZero(snapshot, null, false, 0, base_ms + 1) == null);
    }
}

/// The counts a writer step leaves, with the writer's record of when each
/// zero began (kept while a port stays 0, as the writer does).
fn writerFile(arena: Allocator, counts: std.json.ObjectMap, zeros: *std.StringArrayHashMapUnmanaged(i64), at: i64) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var shown: std.ArrayList(u8) = .empty;
    var next: std.StringArrayHashMapUnmanaged(i64) = .empty;
    try text.append(arena, '{');
    var it = counts.iterator();
    while (it.next()) |e| {
        const n = e.value_ptr.integer;
        try text.print(arena, "\"{s}\":{d},", .{ e.key_ptr.*, n });
        if (n > 0) {
            try shown.print(arena, "{s}\"{s}\":{d}", .{ if (shown.items.len > 0) "," else "", e.key_ptr.*, n });
        } else try next.put(arena, e.key_ptr.*, zeros.get(e.key_ptr.*) orelse at);
    }
    zeros.* = next;
    try text.print(arena, "\"harness\":{{\"v\":1,\"writers\":[{{\"pid\":7,\"start\":9,\"ports\":{{{s}}},\"held\":[]}}],\"zeros\":{{", .{shown.items});
    var z = zeros.iterator();
    var first = true;
    while (z.next()) |e| {
        try text.print(arena, "{s}\"{s}\":{d}", .{ if (first) "" else ",", e.key_ptr.*, e.value_ptr.* });
        first = false;
    }
    try text.appendSlice(arena, "}}}\n");
    return text.items;
}

test "preview consumer vectors: every writer step's stop answer holds after the grace" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const vectors = try std.json.parseFromSliceLeaky(std.json.Value, arena, @embedFile("preview_consumers_vectors.json"), .{});
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, ".codegraff");
    var checked: usize = 0;
    for (vectors.object.get("writer").?.array.items) |case| {
        const name = case.object.get("name").?.string;
        errdefer std.debug.print("writer vector failed: {s}\n", .{name});
        var zeros: std.StringArrayHashMapUnmanaged(i64) = .empty;
        var at: i64 = base_ms - 1;
        const started = at;
        for (case.object.get("steps").?.array.items) |step| {
            at = if (step.object.get("at")) |t| t.integer else at + 1;
            const text = try writerFile(arena, step.object.get("counts").?.object, &zeros, at);
            const stop = step.object.get("stop") orelse continue;
            const snapshot = try roundTrip(io, arena, tmp, home, text);
            var ports = stop.object.iterator();
            while (ports.next()) |e| {
                const expected = e.value_ptr.bool;
                const listeners = try listenerOn(arena, try std.fmt.parseInt(u16, e.key_ptr.*, 10));
                try testing.expectEqual(expected, snapshot.allListenersEmpty(listeners));
                const zero = guard.previewZero(snapshot, listeners, false, started, at + @as(i64, @intCast(grace)));
                try testing.expectEqual(expected, zero != null);
                if (zero) |z| {
                    var late: preview.Settled = .{};
                    try testing.expect(late.observe(z, z.since + @as(i64, @intCast(grace)), grace));
                    var early: preview.Settled = .{};
                    try testing.expect(!early.observe(z, z.since + @as(i64, @intCast(grace)) - 1, grace));
                }
                // Pinned or unverifiable jobs never stop, whatever the file says.
                try testing.expect(guard.previewZero(snapshot, listeners, true, started, at + 1) == null);
                try testing.expect(guard.previewZero(snapshot, null, false, started, at + 1) == null);
                checked += 1;
            }
        }
    }
    try testing.expect(checked >= 20);
}

fn zeroOf(arena: Allocator, text: []const u8, listeners: []const u8, started: i64, now: i64) !?preview.Zero {
    return guard.previewZero(try parse(arena, text), listeners, false, started, now);
}

const g: i64 = @intCast(grace);

test "recorded zero: just written keeps, older than the grace stops" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":1800000000000}}}";
    var state: preview.Settled = .{};
    try testing.expect(!state.observe(try zeroOf(arena, text, "127.0.0.1:5173", 0, base_ms), base_ms, grace));
    try testing.expect(!state.observe(try zeroOf(arena, text, "127.0.0.1:5173", 0, base_ms + g - 1), base_ms + g - 1, grace));
    // The file is untouched; the engine's clock, not its mtime, advances.
    try testing.expect(state.observe(try zeroOf(arena, text, "127.0.0.1:5173", 0, base_ms + g), base_ms + g, grace));
    // A first look at an already-old zero needs no second wait.
    var fresh_state: preview.Settled = .{};
    try testing.expect(fresh_state.observe(try zeroOf(arena, text, "[::1]:5173, 127.0.0.1:5173", 0, base_ms + 5 * g), base_ms + 5 * g, grace));
    // A grace of 0 disables the path.
    var off: preview.Settled = .{};
    try testing.expect(!off.observe(try zeroOf(arena, text, "127.0.0.1:5173", 0, base_ms + g), base_ms + g, 0));
}

test "recorded zero: a dead writer's stale state never stops the job" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zero = "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":1800000000000}}}";
    // Past the writer's ttl, or recorded before this job started.
    try testing.expect(try zeroOf(arena, zero, "127.0.0.1:5173", 0, base_ms + preview.zero_ttl_ms + 1) == null);
    try testing.expect(try zeroOf(arena, zero, "127.0.0.1:5173", base_ms + 1, base_ms + g) == null);
    // A crashed writer keeps its count until a live one retires it.
    const crashed = "{\"5173\":1,\"harness\":{\"v\":1,\"writers\":[{\"pid\":7,\"start\":9,\"ports\":{\"5173\":1},\"held\":[]}],\"zeros\":{}}}";
    try testing.expect(try zeroOf(arena, crashed, "127.0.0.1:5173", 0, base_ms + g) == null);
    // A recorded writer that shows, holds or overflowed the port vouches for nothing.
    for ([_][]const u8{
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[{\"pid\":7,\"start\":9,\"ports\":{\"5173\":1},\"held\":[]}],\"zeros\":{\"5173\":1800000000000}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[{\"pid\":7,\"start\":9,\"ports\":{},\"held\":[5173]}],\"zeros\":{\"5173\":1800000000000}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[{\"pid\":7,\"start\":9,\"ports\":{},\"held\":[],\"overflow\":true}],\"zeros\":{\"5173\":1800000000000}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[7],\"zeros\":{\"5173\":1800000000000}}}",
    }) |text| try testing.expect(try zeroOf(arena, text, "127.0.0.1:5173", 0, base_ms + g) == null);
}

test "recorded zero: a reopened port starts the grace again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: preview.Settled = .{};
    const first = "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":1800000000000}}}";
    try testing.expect(!state.observe(try zeroOf(arena, first, "127.0.0.1:5173", 0, base_ms + 1000), base_ms + 1000, grace));
    // Reopened: the count is 1 and the zero time is gone.
    const open = "{\"5173\":1,\"harness\":{\"v\":1,\"writers\":[{\"pid\":7,\"start\":9,\"ports\":{\"5173\":1},\"held\":[]}],\"zeros\":{}}}";
    try testing.expect(!state.observe(try zeroOf(arena, open, "127.0.0.1:5173", 0, base_ms + 2000), base_ms + 2000, grace));
    // Closed again: a new zero time, even if a poll missed the open.
    const again = "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":1800000020000}}}";
    try testing.expect(!state.observe(try zeroOf(arena, again, "127.0.0.1:5173", 0, base_ms + g + 1000), base_ms + g + 1000, grace));
    try testing.expect(state.observe(try zeroOf(arena, again, "127.0.0.1:5173", 0, base_ms + 20_000 + g), base_ms + 20_000 + g, grace));
}

test "recorded zero: a changed listener set restarts the grace" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"3000\":0,\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"3000\":1800000000000,\"5173\":1800000000000}}}";
    var state: preview.Settled = .{};
    try testing.expect(!state.observe(try zeroOf(arena, text, "127.0.0.1:5173", 0, base_ms + 1000), base_ms + 1000, grace));
    try testing.expect(!state.observe(try zeroOf(arena, text, "127.0.0.1:5173, 127.0.0.1:3000", 0, base_ms + g), base_ms + g, grace));
    try testing.expect(!state.observe(try zeroOf(arena, text, "127.0.0.1:5173, 127.0.0.1:3000", 0, base_ms + 2 * g - 1), base_ms + 2 * g - 1, grace));
    try testing.expect(state.observe(try zeroOf(arena, text, "127.0.0.1:5173, 127.0.0.1:3000", 0, base_ms + 2 * g), base_ms + 2 * g, grace));
    // Every listening port needs its own zero time.
    try testing.expect(try zeroOf(arena, text, "127.0.0.1:5173, 127.0.0.1:8080", 0, base_ms + g) == null);
}

test "recorded zero: malformed or missing times keep the job" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"5173\":0}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":\"1800000000000\"}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":1.8e12}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":-1}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":0}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":1800000999999}}}",
        "{\"5173\":0,\"harness\":{\"v\":2,\"writers\":[],\"zeros\":{\"5173\":1800000000000}}}",
        "{\"5173\":0,\"harness\":{\"v\":1,\"zeros\":{\"5173\":1800000000000}}}",
        "{\"5173\":0,\"harness\":[1]}",
        "{\"5173\":1,\"harness\":{\"v\":1,\"writers\":[],\"zeros\":{\"5173\":1800000000000}}}",
    }) |text| {
        errdefer std.debug.print("kept file stopped: {s}\n", .{text});
        try testing.expect(try zeroOf(arena, text, "127.0.0.1:5173", 0, base_ms + g) == null);
        try testing.expect(!(try parse(arena, text)).hasZeroRecord(0, base_ms + g));
    }
    // A clock that moved backwards never counts as time served.
    var state: preview.Settled = .{};
    try testing.expect(!state.observe(.{ .since = base_ms, .listeners = 1 }, base_ms - 1, grace));
    try testing.expect(!state.observe(.{ .since = base_ms, .listeners = 2 }, base_ms + 10, grace));
    try testing.expect(!state.observe(.{ .since = base_ms, .listeners = 2 }, base_ms + 5, grace));
}
