//! Locate redundant reads without rewriting history. Only the result of a
//! matching read call qualifies, never another tool (notably ask_user) that
//! happened to return the same text. Borrow all keys from the live history;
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

// Only an unqualified whole-file read supersedes an older version. A
// line range, filtered read or preview is not evidence about the full file.
fn wholePath(arena: Allocator, args: ?Value) ?[]const u8 {
    const raw = args orelse return null;
    const obj = if (raw == .string) std.json.parseFromSliceLeaky(Value, arena, raw.string, .{}) catch return null else raw;
    if (obj != .object or obj.object.count() != 1) return null;
    const path = str(obj, "path");
    return if (path.len == 0) null else path;
}

const Scan = struct {
    gpa: Allocator,
    scratch: Allocator,
    min_bytes: usize,
    pending: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    files: std.StringHashMapUnmanaged(*Value) = .empty,
    // StringHashMap compares the entire body, not just its hash or preview.
    last: std.StringHashMapUnmanaged(*Value) = .empty,
    older: std.ArrayList(*Value) = .empty,

    fn call(self: *Scan, id: []const u8, name: []const u8, args: ?Value) !void {
        if (id.len == 0) return;
        if (std.mem.eql(u8, name, "read_file") or std.mem.eql(u8, name, "read_tool_result")) {
            const path = if (self.min_bytes == 4096 and std.mem.eql(u8, name, "read_file")) wholePath(self.scratch, args) else null;
            try self.pending.put(self.gpa, id, path);
        } else _ = self.pending.remove(id);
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
        if (slot.* != .string or slot.string.len < self.min_bytes or std.mem.startsWith(u8, slot.string, "[error]")) return;
        if (matching.value) |path| {
            if (std.mem.indexOf(u8, slot.string, "[compaction-pruned:") != null or
                std.mem.indexOf(u8, slot.string, ".graff/tool-results/") != null) return;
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

/// Return borrowed string slots in history order of discovery. Caller owns
/// the list, not the slots. Allocation failure leaves every message intact.
pub fn olderCopies(gpa: Allocator, items: []const Value, cutoff: usize, min_bytes: usize) !std.ArrayList(*Value) {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var scan: Scan = .{ .gpa = gpa, .scratch = scratch.allocator(), .min_bytes = min_bytes };
    defer scan.files.deinit(gpa);
    defer scan.pending.deinit(gpa);
    defer scan.last.deinit(gpa);
    errdefer scan.older.deinit(gpa);
    for (items, 0..) |msg, i| try scan.message(msg, i >= cutoff);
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

test "repeated reads: only full reads of the same path can supersede different bytes under high pressure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const history = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\[
        \\ {"type":"function_call","id":"a","name":"read_file","arguments":"{\"path\":\"file\"}"},
        \\ {"type":"function_call_output","call_id":"a","output":""},
        \\ {"type":"function_call","id":"b","name":"read_file","arguments":{"path":"file","start_line":2}},
        \\ {"type":"function_call_output","call_id":"b","output":""},
        \\ {"type":"function_call","id":"c","name":"read_file","arguments":{"path":"file"}},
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
