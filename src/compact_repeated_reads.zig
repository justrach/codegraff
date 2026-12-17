//! Locate redundant reads without rewriting history. Only the result of a
//! matching read call qualifies, never another tool (notably ask_user) that
//! happened to return the same text. Borrow result bodies from live history;
//! callers must finish the scan before replacing any strings.
const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

fn str(item: Value, key: []const u8) []const u8 {
    if (item != .object) return "";
    const v = item.object.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn is(item: Value, key: []const u8, expected: []const u8) bool {
    return std.mem.eql(u8, str(item, key), expected);
}

fn parts(item: Value, key: []const u8) []Value {
    const v = item.object.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

// Only absolute paths identify a file across an unrecorded cwd change
// (e.g. /workspace or resume). Relative paths still qualify by exact bytes.
fn wholePath(arena: Allocator, args: ?Value) ?[]const u8 {
    const raw = args orelse return null;
    const obj = if (raw == .string) std.json.parseFromSliceLeaky(Value, arena, raw.string, .{}) catch return null else raw;
    if (obj != .object or obj.object.count() != 1) return null;
    const path = str(obj, "path");
    return if (std.fs.path.isAbsolute(path)) path else null;
}

/// An exact later copy exists at the time of this pass. Don't suggest it is
/// still current, or depend on another message surviving a future compaction.
pub const duplicate_note = "[compaction-pruned: duplicate read_file output; identical bytes in a later read at pruning time]";
const small_floor = 1024;
// Saved locally, omitted by session_wake.writeWire. Older unmarked function
// results may be errors even when their text looks identical to file bytes.
pub const read_origin = "read_file_ok";

/// Most source windows are much smaller than a whole file. Only coalesce
/// the same literal path and range, never compacted or filtered views.
fn windowKey(arena: Allocator, raw: Value) !?[]const u8 {
    const Args = struct {
        path: []const u8,
        start_line: ?i64 = null,
        end_line: ?i64 = null,
        compact: ?bool = null,
        contains: ?[]const u8 = null,
    };
    const args = (if (raw == .string)
        std.json.parseFromSliceLeaky(Args, arena, raw.string, .{})
    else
        std.json.parseFromValueLeaky(Args, arena, raw, .{})) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (args.path.len == 0 or (args.compact orelse false)) return null;
    if (args.contains) |needle| if (needle.len != 0) return null;
    if ((args.start_line orelse 1) < 1 or (args.end_line orelse std.math.maxInt(i64)) < (args.start_line orelse 1)) return null;
    return try std.fmt.allocPrint(arena, "{d}:{d}:{s}", .{ args.start_line orelse 0, args.end_line orelse 0, args.path });
}

/// True when `body` is already a spilled handle or compaction-pruned digest.
pub fn isAlreadySpilled(body: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, body, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "[tool output spilled")) return true;
    if (std.mem.startsWith(u8, trimmed, "[spilled")) return true;
    if (std.mem.indexOf(u8, body, "[tool result handle:") != null) return true;
    if (std.mem.indexOf(u8, body, ".graff/tool-results/") != null) return true;
    if (std.mem.indexOf(u8, body, "[compaction-pruned:") != null) return true;
    return false;
}

const Scan = struct {
    gpa: Allocator,
    scratch: Allocator,
    min_bytes: usize,
    pending: std.StringHashMapUnmanaged(?Value) = .empty,
    windows: std.StringHashMapUnmanaged(*Value) = .empty,
    small: std.ArrayList(*Value) = .empty,
    small_savings: usize = 0,
    files: std.StringHashMapUnmanaged(*Value) = .empty,
    // StringHashMap compares the entire body, not just its hash or preview.
    last: std.StringHashMapUnmanaged(*Value) = .empty,
    older: std.ArrayList(*Value) = .empty,

    fn call(self: *Scan, id: []const u8, name: []const u8, args: ?Value) !void {
        if (std.mem.eql(u8, name, "workspace")) {
            const raw = args orelse Value.null;
            const obj = if (raw == .string) std.json.parseFromSliceLeaky(Value, self.scratch, raw.string, .{}) catch Value.null else raw;
            if (!is(obj, "action", "list") and !is(obj, "action", "gc")) {
                // Forget candidates, not savings already proved within a tree.
                // A delayed result from the old checkout cannot seed the new one.
                self.pending.clearRetainingCapacity();
                self.windows.clearRetainingCapacity();
                self.files.clearRetainingCapacity();
                self.last.clearRetainingCapacity();
            }
        }
        if (id.len == 0) return;
        const file = std.mem.eql(u8, name, "read_file");
        if (file or std.mem.eql(u8, name, "read_tool_result")) {
            try self.pending.put(self.gpa, id, if (file) args else null);
        } else _ = self.pending.remove(id);
    }

    fn smallResult(self: *Scan, args: Value, slot: *Value, protected: bool) !void {
        const body = slot.string;
        const key = try windowKey(self.scratch, args) orelse return;
        // A changed version starts a new run even if the file later reverts.
        if (self.windows.fetchRemove(key)) |prev| {
            if (prev.value != slot and std.mem.eql(u8, prev.value.string, body)) {
                try self.small.append(self.gpa, prev.value);
                self.small_savings +|= body.len - duplicate_note.len;
            }
        }
        if (!protected) try self.windows.put(self.gpa, key, slot);
    }

    fn result(self: *Scan, item: Value, id_key: []const u8, body_key: []const u8, protected: bool) !void {
        const matching = self.pending.fetchRemove(str(item, id_key)) orelse return;
        if (item.object.get("is_error")) |err| if (err != .bool or err.bool) return;
        var slot = item.object.getPtr(body_key) orelse return;
        // Never remove a part from a multi-part result or an image.
        if (slot.* == .array) {
            const content = slot.array.items;
            if (content.len != 1 or !is(content[0], "type", "text")) return;
            slot = content[0].object.getPtr("text") orelse return;
        }
        if (slot.* != .string or slot.string.len < @min(small_floor, self.min_bytes) or std.mem.startsWith(u8, slot.string, "[error]")) return;
        const body = slot.string;
        if (isAlreadySpilled(body) or std.mem.indexOf(u8, body, "[read_file preview:") != null or
            std.mem.indexOf(u8, body, "[tool output truncated") != null or
            std.mem.indexOf(u8, body, "[tool result truncated") != null) return;
        if (slot.string.len < self.min_bytes) {
            if (!std.mem.eql(u8, body_key, "content")) {
                if (!is(item, @import("session_wake.zig").origin_key, read_origin)) return;
                if (is(item, "type", "function_result") and !is(item, "name", "read_file")) return;
            }
            return self.smallResult(matching.value orelse return, slot, protected);
        }
        const path_only = if (self.min_bytes == 4096) wholePath(self.scratch, matching.value) else null;
        if (path_only) |path| {
            if (self.files.fetchRemove(path)) |prev| {
                if (prev.value != slot) try self.older.append(self.gpa, prev.value);
            }
            if (!protected) try self.files.put(self.gpa, path, slot);
            return;
        }
        if (self.last.fetchRemove(slot.string)) |prev| {
            if (prev.value != slot) try self.older.append(self.gpa, prev.value);
        }
        // A protected result can prove an older one redundant but is never
        // itself a candidate, even if the protected suffix repeats it again.
        if (!protected) try self.last.put(self.gpa, slot.string, slot);
    }

    fn message(self: *Scan, msg: Value, protected: bool) !void {
        if (msg != .object) return;
        if (is(msg, "type", "function_call")) {
            const id = str(msg, "call_id");
            return self.call(if (id.len == 0) str(msg, "id") else id, str(msg, "name"), msg.object.get("arguments"));
        }
        if (is(msg, "type", "function_call_output")) return self.result(msg, "call_id", "output", protected);
        if (is(msg, "type", "function_result")) return self.result(msg, "call_id", "result", protected);
        if (is(msg, "role", "tool")) return self.result(msg, "tool_call_id", "content", protected);
        if (is(msg, "role", "assistant")) {
            self.pending.clearRetainingCapacity();
            for (parts(msg, "tool_calls")) |tc| {
                if (tc != .object) continue;
                const function = tc.object.get("function") orelse continue;
                if (function != .object) continue;
                try self.call(str(tc, "id"), str(function, "name"), function.object.get("arguments"));
            }
            for (parts(msg, "content")) |block| {
                if (is(block, "type", "tool_use")) try self.call(str(block, "id"), str(block, "name"), block.object.get("input"));
            }
        } else if (is(msg, "role", "user") or is(msg, "type", "user_input")) {
            for (parts(msg, "content")) |block| {
                if (is(block, "type", "tool_result")) try self.result(block, "tool_use_id", "content", protected);
            }
            self.pending.clearRetainingCapacity();
        }
    }
};

/// Return borrowed string slots, large first. Caller owns the list, not the
/// slots. Allocation failure leaves every message intact.
pub fn olderCopies(gpa: Allocator, items: []const Value, cutoff: usize, min_bytes: usize) !std.ArrayList(*Value) {
    return olderCopiesWithNetFloor(gpa, items, cutoff, min_bytes, min_bytes);
}

/// Only the aggregate savings gate for exact small windows may scale down.
/// Keep the preview and whole-file supersession rules tied to min_bytes.
pub fn olderCopiesWithNetFloor(gpa: Allocator, items: []const Value, cutoff: usize, min_bytes: usize, min_net_bytes: usize) !std.ArrayList(*Value) {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var scan: Scan = .{ .gpa = gpa, .scratch = scratch.allocator(), .min_bytes = min_bytes };
    defer scan.windows.deinit(gpa);
    defer scan.small.deinit(gpa);
    defer scan.files.deinit(gpa);
    defer scan.pending.deinit(gpa);
    defer scan.last.deinit(gpa);
    errdefer scan.older.deinit(gpa);
    for (items, 0..) |msg, i| try scan.message(msg, i >= cutoff);
    if (scan.small_savings >= min_net_bytes) try scan.older.appendSlice(gpa, scan.small.items);
    return scan.older;
}

test "repeated reads: match call ids across wire shapes and keep the newest identical body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const history = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\[
        \\ {"role":"assistant","tool_calls":[{"id":"a","function":{"name":"ask_user"}},{"id":"b","function":{"name":"read_file"}}]},
        \\ {"role":"tool","tool_call_id":"b","content":"same"},
        \\ {"role":"tool","tool_call_id":"a","content":"same"},
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"c","name":"read_file"}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"c","content":[{"type":"text","text":"same"}]},{"type":"text","text":"same"}]},
        \\ {"type":"function_call","call_id":"d","name":"read_tool_result"},
        \\ {"type":"function_call_output","call_id":"d","output":"same"},
        \\ {"type":"function_call","id":"e","name":"read_file"},
        \\ {"type":"function_result","call_id":"e","name":"read_file","result":[{"type":"text","text":"same"}]}
        \\]
    , .{});
    const items = history.array.items;
    var copies = try olderCopies(std.testing.allocator, items, items.len, 4);
    defer copies.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), copies.items.len);
    try std.testing.expect(copies.items[0] == items[1].object.getPtr("content").?);
    const part = items[4].object.get("content").?.array.items[0].object.get("content").?.array.items[0];
    try std.testing.expect(copies.items[1] == part.object.getPtr("text").?);
    try std.testing.expect(copies.items[2] == items[6].object.getPtr("output").?);
    var protected = try olderCopies(std.testing.allocator, items, 4, 4);
    defer protected.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), protected.items.len);
    try std.testing.expect(protected.items[0] == copies.items[0]);
}

test "repeated reads: workspace calls separate identical results across wire formats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const history = try std.json.parseFromSliceLeaky(Value, a,
        \\[
        \\ {"role":"assistant","tool_calls":[{"id":"a","function":{"name":"read_file","arguments":"{\"path\":\"app\"}"}}]},
        \\ {"role":"tool","tool_call_id":"a","content":""},
        \\ {},
        \\ {"role":"assistant","tool_calls":[{"id":"b","function":{"name":"read_file","arguments":"{\"path\":\"app\"}"}}]},
        \\ {"role":"tool","tool_call_id":"b","content":""},
        \\ {"role":"assistant","tool_calls":[{"id":"c","function":{"name":"read_file","arguments":"{\"path\":\"app\"}"}}]},
        \\ {"role":"tool","tool_call_id":"c","content":""}
        \\]
    , .{});
    const items = history.array.items;
    const bytes = try a.alloc(u8, 9000);
    @memset(bytes, 'a');
    const switches = try std.json.parseFromSliceLeaky(Value, a,
        \\[
        \\ {"type":"function_call","call_id":"w","name":"workspace","arguments":{"action":"create"}},
        \\ {"type":"function_call","id":"w","name":"workspace","arguments":{"action":"use"}},
        \\ {"role":"assistant","tool_calls":[{"id":"w","function":{"name":"workspace","arguments":"{\"action\":\"use\"}"}}]},
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"w","name":"workspace","input":{"action":"create"}}]}
        \\]
    , .{});
    for (switches.array.items) |boundary| {
        items[2] = boundary;
        for ([_]usize{ 2048, 5000, 9000 }) |size| {
            for ([_]usize{ 1, 4, 6 }) |i| items[i].object.getPtr("content").?.* = .{ .string = bytes[0..size] };
            var copies = try olderCopiesWithNetFloor(std.testing.allocator, items, 6, if (size == 9000) 8192 else 4096, 1024);
            defer copies.deinit(std.testing.allocator);
            try std.testing.expectEqual(1, copies.items.len);
            try std.testing.expect(copies.items[0] == items[4].object.getPtr("content").?);
        }
    }
}

test "repeated reads: changed relative paths and previews do not supersede earlier worktree evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const history = try std.json.parseFromSliceLeaky(Value, a,
        \\[
        \\ {"type":"function_call","id":"a","name":"read_file","arguments":{"path":"app"}},
        \\ {"type":"function_call_output","call_id":"a","output":""},
        \\ {"type":"function_call","id":"b","name":"read_file","arguments":{"path":"app"}},
        \\ {"type":"function_call_output","call_id":"b","output":""}
        \\]
    , .{});
    const items = history.array.items;
    const first = try a.alloc(u8, 5000);
    const later = try a.alloc(u8, 5000);
    @memset(first, 'a');
    @memset(later, 'b');
    items[1].object.getPtr("output").?.* = .{ .string = first };
    items[3].object.getPtr("output").?.* = .{ .string = later };
    // Slash switches or restored sessions may have no tool-call boundary.
    for ([_][]const u8{ "", "[read_file preview:", "[tool output truncated", "[tool result truncated" }) |prefix| {
        if (prefix.len != 0) {
            for ([_]usize{ 0, 2 }) |i| items[i].object.get("arguments").?.object.getPtr("path").?.* = .{ .string = "/src/app" };
            @memcpy(later[0..prefix.len], prefix);
        }
        var copies = try olderCopies(std.testing.allocator, items, 2, 4096);
        defer copies.deinit(std.testing.allocator);
        try std.testing.expectEqual(0, copies.items.len);
    }
}

test "repeated reads: only full reads of the same absolute path can supersede different bytes under high pressure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const history = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\[
        \\ {"type":"function_call","id":"a","name":"read_file","arguments":"{\"path\":\"/src/file\"}"},
        \\ {"type":"function_call_output","call_id":"a","output":""},
        \\ {"type":"function_call","id":"b","name":"read_file","arguments":{"path":"/src/file","start_line":2}},
        \\ {"type":"function_call_output","call_id":"b","output":""},
        \\ {"type":"function_call","id":"c","name":"read_file","arguments":{"path":"/src/file"}},
        \\ {"type":"function_call_output","call_id":"c","output":""}
        \\]
    , .{});
    const items = history.array.items;
    for (0..3) |i| {
        const bytes = try arena.allocator().alloc(u8, 9000);
        @memset(bytes, @intCast('a' + i));
        items[2 * i + 1].object.getPtr("output").?.* = .{ .string = bytes };
    }
    var low = try olderCopies(std.testing.allocator, items, 4, 8192);
    defer low.deinit(std.testing.allocator);
    try std.testing.expectEqual(0, low.items.len);
    var high = try olderCopies(std.testing.allocator, items, 4, 4096);
    defer high.deinit(std.testing.allocator);
    try std.testing.expectEqual(1, high.items.len);
    try std.testing.expect(high.items[0] == items[1].object.getPtr("output").?);
}

test "repeated reads: no guessed matches on changed, failed, multipart or unpaired results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const history = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\[
        \\ {"role":"assistant","content":[{"type":"tool_use","id":"a","name":"read_file"},{"type":"tool_use","id":"b","name":"read_file"}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"a","is_error":true,"content":"same"},{"type":"tool_result","tool_use_id":"b","content":[{"type":"text","text":"same"},{"type":"image"}]}]},
        \\ {"type":"function_call_output","call_id":"missing","output":"same"},
        \\ {"type":"function_call","call_id":"c","name":"read_file"},
        \\ {"type":"function_call_output","call_id":"c","output":"sAme"},
        \\ {"type":"function_call","call_id":"d","name":"read_file"},
        \\ {"type":"function_call_output","call_id":"d","output":"same"}
        \\]
    , .{});
    const items = history.array.items;
    var copies = try olderCopies(std.testing.allocator, items, items.len, 4);
    defer copies.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), copies.items.len);
}

test "repeated reads: net aggregate threshold ignores errors, images, edits, different ranges and versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var history = std.json.Array.init(a);
    const bytes = try a.alloc(u8, 1024);
    @memset(bytes, 'x');
    var eligible: [6]*Value = undefined;
    for (&eligible, 0..) |*candidate, i| {
        const pair = try std.json.parseFromSliceLeaky(Value, a,
            \\[
            \\ {"role":"assistant","content":[
            \\  {"type":"tool_use","id":"a","name":"read_file","input":{"path":"a"}},
            \\  {"type":"tool_use","id":"b","name":"read_file","input":{"path":"b"}},
            \\  {"type":"tool_use","id":"c","name":"read_file","input":{"path":"c"}},
            \\  {"type":"tool_use","id":"d","name":"read_file","input":{"path":"d","compact":true}},
            \\  {"type":"tool_use","id":"e","name":"edit_file","input":{"path":"e"}},
            \\  {"type":"tool_use","id":"f","name":"read_file","input":{"path":"f"}},
            \\  {"type":"tool_use","id":"g","name":"read_file","input":{"path":"g","start_line":1}},
            \\  {"type":"tool_use","id":"h","name":"read_file","input":{"path":"h"}},
            \\  {"type":"tool_use","id":"i","name":"read_file","input":{"path":"i"}},
            \\  {"type":"tool_use","id":"j","name":"read_file","input":{"path":"j"}}
            \\ ]},
            \\ {"role":"user","content":[
            \\  {"type":"tool_result","tool_use_id":"b","content":"","is_error":true},
            \\  {"type":"tool_result","tool_use_id":"a","content":[{"type":"text","text":""}]},
            \\  {"type":"tool_result","tool_use_id":"c","content":[{"type":"text","text":""},{"type":"image"}]},
            \\  {"type":"tool_result","tool_use_id":"d","content":""},
            \\  {"type":"tool_result","tool_use_id":"e","content":""},
            \\  {"type":"tool_result","tool_use_id":"f","content":""},
            \\  {"type":"tool_result","tool_use_id":"g","content":""},
            \\  {"type":"tool_result","tool_use_id":"h","content":""},
            \\  {"type":"tool_result","tool_use_id":"i","content":""},
            \\  {"type":"tool_result","tool_use_id":"j","content":""}
            \\ ]}
            \\]
        , .{});
        const calls = parts(pair.array.items[0], "content");
        calls[6].object.get("input").?.object.getPtr("start_line").?.* = .{ .integer = @intCast(i + 1) };
        const outputs = parts(pair.array.items[1], "content");
        for (outputs) |output| {
            var slot = output.object.getPtr("content").?;
            if (slot.* == .array) slot = slot.array.items[0].object.getPtr("text").?;
            slot.* = .{ .string = bytes };
        }
        candidate.* = parts(outputs[1], "content")[0].object.getPtr("text").?;
        const changed = try a.dupe(u8, bytes);
        changed[512] = @intCast(i % 2 + '0');
        outputs[5].object.getPtr("content").?.* = .{ .string = changed };
        outputs[7].object.getPtr("content").?.* = .{ .string = try std.fmt.allocPrint(a, "[error] {s}", .{bytes}) };
        outputs[8].object.getPtr("content").?.* = .{ .string = try std.fmt.allocPrint(a, "{s}\n[tool result handle: tr_1]", .{bytes}) };
        outputs[9].object.getPtr("content").?.* = .{ .string = bytes[0..1023] };
        try history.appendSlice(pair.array.items);
    }
    // Four copies total 4096 raw bytes but don't clear the high tier net.
    var four = try olderCopies(std.testing.allocator, history.items[0..10], 10, 4096);
    defer four.deinit(std.testing.allocator);
    try std.testing.expectEqual(0, four.items.len);
    var low = try olderCopies(std.testing.allocator, history.items, 10, 8192);
    defer low.deinit(std.testing.allocator);
    try std.testing.expectEqual(0, low.items.len);
    var high = try olderCopies(std.testing.allocator, history.items, 10, 4096);
    defer high.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(*Value, eligible[0..5], high.items);
}
