//! Small names-only execution ledger inside the atomic receipt snapshot.
//! An incomplete batch is uncertain as a whole: calls can run in parallel.
//! A saved result is not a claim of success (or of a background job exiting).
const std = @import("std");
const Io = std.Io;
const capacity = 64;
// Append-only on disk. Unknown/custom names never enter the journal.
const Tool = enum(u8) {
    other,
    read_file,
    codedb,
    load_tool_schemas,
    todo_read,
    check_job,
    list_dir,
    read_image,
    bash,
    shell,
    edit_file,
    write_file,
    subagent,
    workflow,
    ask_user,
    todo_write,
    read_tool_result,

    fn from(name: []const u8) Tool {
        return std.meta.stringToEnum(Tool, name) orelse .other;
    }

    fn readOnly(self: Tool) bool {
        return self == .read_tool_result or @import("history_wire.zig").isReadOnlyTool(@tagName(self));
    }
};
const header_bytes = 8 + 4 + 4 + 4 + 4;
pub const max_bytes = header_bytes + 2 * capacity;
const State = enum(u8) { result_saved, unconfirmed, not_started, cancelled, background, failed };
const Step = struct { tool: Tool, state: State, readOnly: bool };

// Keep provisional outcomes out of the journal until session.saveSession
// succeeds. A simultaneous steer must still publish an unconfirmed batch.
pub const Results = struct {
    states: [capacity]State = @splat(.result_saved),
    review: u32 = 0,
    count: usize = 0,

    pub fn stage(self: *Results, batch: []const @import("tools.zig").ExecResult) void {
        self.* = .{ .count = batch.len };
        for (batch, 0..) |r, i| {
            const state: State = if (r.not_started) .not_started else if (r.cancelled) .cancelled else if (r.pending) .background else if (r.is_error) .failed else .result_saved;
            if (state == .cancelled or state == .background) self.review += 1;
            if (i >= batch.len -| capacity) self.states[i - (batch.len -| capacity)] = state;
        }
    }
};

pub const Ledger = struct {
    updated: i64 = 0,
    saved: u32 = 0,
    pending: u32 = 0,
    possible_effects: u32 = 0,
    review: u32 = 0,
    recent: [capacity]Tool = @splat(.other),
    states: [capacity]State = @splat(.unconfirmed),

    fn len(self: Ledger) usize {
        return @min(capacity, self.saved +| self.pending);
    }

    pub fn record(self: *Ledger, names: ?[]const []const u8, results: *const Results, now: i64) !void {
        if (names) |batch| {
            if (self.pending != 0 or batch.len == 0 or batch.len > std.math.maxInt(u32) - self.saved) return error.InvalidToolBatch;
            const keep = @min(self.len(), capacity -| batch.len);
            const start = self.len() - keep;
            std.mem.copyForwards(Tool, self.recent[0..keep], self.recent[start..][0..keep]);
            std.mem.copyForwards(State, self.states[0..keep], self.states[start..][0..keep]);
            @memset(self.states[keep..], .unconfirmed);
            for (batch, 0..) |name, i| {
                const tool = Tool.from(name);
                if (!tool.readOnly()) self.possible_effects += 1;
                if (i >= batch.len -| capacity) self.recent[keep + (i - (batch.len -| capacity))] = tool;
            }
            self.pending = @intCast(batch.len);
        } else {
            if (self.pending == 0 or results.count != self.pending) return error.InvalidToolBatch;
            const confirmed = @min(capacity, self.pending);
            @memcpy(self.states[self.len() - confirmed .. self.len()], results.states[0..confirmed]);
            self.review += results.review;
            self.saved += self.pending;
            self.pending = 0;
            self.possible_effects = 0;
        }
        self.updated = now;
    }

    pub fn size(self: Ledger) usize {
        return header_bytes + 2 * self.len();
    }

    pub fn write(self: Ledger, w: *Io.Writer) !void {
        try w.writeInt(i64, self.updated, .little);
        try w.writeInt(u32, self.saved, .little);
        try w.writeInt(u32, self.pending, .little);
        try w.writeInt(u32, self.possible_effects, .little);
        try w.writeInt(u32, self.review, .little);
        for (self.recent[0..self.len()], self.states[0..self.len()]) |tool, state| {
            try w.writeByte(@backingInt(tool));
            try w.writeByte(@backingInt(state));
        }
    }

    pub fn read(r: *Io.Reader) !Ledger {
        if (r.bufferedLen() < header_bytes) return error.BadReceiptJournal;
        var ledger: Ledger = .{
            .updated = try r.takeInt(i64, .little),
            .saved = try r.takeInt(u32, .little),
            .pending = try r.takeInt(u32, .little),
            .possible_effects = try r.takeInt(u32, .little),
            .review = try r.takeInt(u32, .little),
        };
        if (ledger.pending > std.math.maxInt(u32) - ledger.saved or ledger.possible_effects > ledger.pending or
            ledger.review > ledger.saved or r.bufferedLen() < 2 * ledger.len()) return error.BadReceiptJournal;
        var effects: usize = 0;
        for (ledger.recent[0..ledger.len()], 0..) |*tool, i| {
            tool.* = std.enums.fromInt(Tool, try r.takeByte()) orelse return error.BadReceiptJournal;
            ledger.states[i] = std.enums.fromInt(State, try r.takeByte()) orelse return error.BadReceiptJournal;
            const pending = i >= ledger.len() -| ledger.pending;
            if ((ledger.states[i] == .unconfirmed) != pending) return error.BadReceiptJournal;
            if (pending and !tool.readOnly()) effects += 1;
        }
        if (effects > ledger.possible_effects or ledger.possible_effects - effects > ledger.pending -| capacity) return error.BadReceiptJournal;
        return ledger;
    }

    pub const View = struct {
        ageMs: u64,
        resultsSaved: u32,
        unconfirmed: u32,
        possibleEffects: u32,
        recent: []const Step,
    };

    pub fn view(self: Ledger, arena: std.mem.Allocator, now: i64) !View {
        const list = try arena.alloc(Step, self.len());
        for (list, self.recent[0..self.len()], 0..) |*item, tool, i| item.* = .{
            .tool = tool,
            .readOnly = tool.readOnly(),
            .state = self.states[i],
        };
        return .{ .ageMs = @intCast(@max(0, now -| self.updated)), .resultsSaved = self.saved, .unconfirmed = self.pending, .possibleEffects = self.possible_effects + self.review, .recent = list };
    }
};
