//! Pure parsing and snapshot-boundary helpers for `async_compact.zig`.
//! Split out to stay well under the 600-line file ceiling.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const Provider = @import("provider.zig").Provider;
const cache_fork = @import("cache_fork.zig");
const compact_cut = @import("compact_cut.zig");
const server_task = @import("server_compact_task.zig");
const handoff_note = @import("compact_handoff_note.zig");
const util = @import("util.zig");

pub fn prefixFingerprint(items: []const Value, snap_len: usize) u64 {
    if (snap_len == 0 or snap_len > items.len) return 0;
    var h = std.hash.Wyhash.init(0x61636d70);
    h.update(std.mem.asBytes(&snap_len));
    var buf_a = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer buf_a.deinit();
    const a = buf_a.allocator();
    if (std.json.Stringify.valueAlloc(a, items[0], .{})) |b| h.update(b) else |_| {}
    if (snap_len > 1) {
        if (std.json.Stringify.valueAlloc(a, items[snap_len - 1], .{})) |b| h.update(b) else |_| {}
    }
    return h.final();
}

pub fn chooseSnapshotEnd(gpa: Allocator, kind: Provider.Kind, items: []const Value) ?usize {
    if (items.len < 4) return null;
    if (cache_fork.endsOnToolCall(items)) return null;
    if (compact_cut.pinOpening(items) != null) return null;
    if (kind == .responses and !server_task.paired(gpa, items)) return null;
    return items.len;
}

pub fn deltaStartsOrphaned(delta: []const Value) bool {
    if (delta.len == 0) return false;
    const first = delta[0];
    if (first != .object) return false;
    if (util.strFieldObj(first.object, "type")) |t| {
        if (std.mem.eql(u8, t, "function_call_output")) return true;
    }
    if (util.strFieldObj(first.object, "role")) |r| {
        if (std.mem.eql(u8, r, "tool")) return true;
    }
    if (first.object.get("content")) |c| if (c == .array) {
        for (c.array.items) |blk| if (blk == .object) {
            if (util.strFieldObj(blk.object, "type")) |bt| {
                if (std.mem.eql(u8, bt, "tool_result")) return true;
            }
        };
    };
    return false;
}

pub fn parseSummaryJson(kind: Provider.Kind, a: Allocator, body: []const u8) ![]const u8 {
    if (kind == .responses) return parseResponsesText(a, body);
    const v = try std.json.parseFromSliceLeaky(Value, a, body, .{ .allocate = .alloc_always });
    if (v != .object) return error.InvalidSummary;
    const root = v.object;
    if (root.get("incomplete")) |inc| if (inc == .bool and inc.bool) return error.IncompleteSummary;
    switch (kind) {
        .anthropic => if (root.get("stop_reason")) |r| if (r != .null) {
            if (r != .string or (!std.mem.eql(u8, r.string, "end_turn") and !std.mem.eql(u8, r.string, "stop_sequence")))
                return error.IncompleteSummary;
        },
        .openai => {
            const choices = root.get("choices") orelse return error.IncompleteSummary;
            if (choices != .array or choices.array.items.len == 0 or choices.array.items[0] != .object) return error.IncompleteSummary;
            if (choices.array.items[0].object.get("finish_reason")) |r| if (r != .null) {
                if (r != .string or !std.mem.eql(u8, r.string, "stop")) return error.IncompleteSummary;
            };
        },
        .interactions, .responses => {},
    }
    const text = std.mem.trim(u8, @import("title.zig").assistantText(kind, root), " \t\r\n");
    if (!handoff_note.usableSummary(text)) return error.EmptySummary;
    return text;
}

fn parseResponsesText(a: Allocator, body: []const u8) ![]const u8 {
    var out = std.json.Array.init(a);
    var saw_incomplete = false;
    var it = std.mem.tokenizeScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const payload = std.mem.trim(u8, line["data:".len..], " ");
        if (payload.len == 0 or std.mem.eql(u8, payload, "[DONE]")) continue;
        const v = std.json.parseFromSliceLeaky(Value, a, payload, .{ .allocate = .alloc_always }) catch continue;
        if (v != .object) continue;
        const t = util.strFieldObj(v.object, "type") orelse continue;
        if (std.mem.eql(u8, t, "response.incomplete") or std.mem.eql(u8, t, "response.failed")) saw_incomplete = true;
        if (std.mem.eql(u8, t, "response.output_item.done")) {
            if (v.object.get("item")) |item| try out.append(item);
        }
    }
    if (saw_incomplete) return error.IncompleteSummary;
    var root: std.json.ObjectMap = .empty;
    try root.put(a, "output", .{ .array = out });
    const text = std.mem.trim(u8, @import("title.zig").assistantText(.responses, root), " \t\r\n");
    if (!handoff_note.usableSummary(text)) return error.EmptySummary;
    return text;
}

pub fn parseServerResponse(standalone: bool, a: Allocator, body: []const u8) ![]const u8 {
    if (standalone) {
        const v = try std.json.parseFromSliceLeaky(Value, a, body, .{ .allocate = .alloc_always });
        if (v != .object) return error.InvalidCompactionResponse;
        const output = v.object.get("output") orelse return error.InvalidCompactionResponse;
        if (output != .array or output.array.items.len == 0) return error.InvalidCompactionResponse;
        return body;
    }
    var compact_item: ?Value = null;
    var saw_incomplete = false;
    var it = std.mem.tokenizeScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const payload = std.mem.trim(u8, line["data:".len..], " ");
        if (payload.len == 0 or std.mem.eql(u8, payload, "[DONE]")) continue;
        const v = std.json.parseFromSliceLeaky(Value, a, payload, .{ .allocate = .alloc_always }) catch continue;
        if (v != .object) continue;
        const t = util.strFieldObj(v.object, "type") orelse continue;
        if (std.mem.eql(u8, t, "response.incomplete") or std.mem.eql(u8, t, "response.failed")) saw_incomplete = true;
        if (std.mem.eql(u8, t, "response.output_item.done")) {
            if (v.object.get("item")) |item| if (item == .object) {
                const itype = util.strFieldObj(item.object, "type") orelse continue;
                if (std.mem.eql(u8, itype, "compaction") or std.mem.eql(u8, itype, "compaction_summary")) compact_item = item;
            };
        }
    }
    if (saw_incomplete) return error.IncompleteCompactionResponse;
    const item = compact_item orelse return error.MissingCompactionItem;
    return try std.json.Stringify.valueAlloc(a, item, .{});
}
