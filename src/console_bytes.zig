//! Byte-level pieces of the line-REPL console (ADR 0388): where the cursor
//! is relative to the start of a row, where a run of terminal bytes may be cut
//! without splitting a UTF-8 character or an escape sequence, and the fixed
//! rings queued output waits in.

const std = @import("std");

/// What a raw item says about the live steering row once it is on screen.
pub const Row = enum(u2) { keep, on, off };

/// Escape-sequence state of a byte stream, carried across writes.
pub const Esc = enum(u3) {
    ground,
    esc,
    /// CSI: ESC [ ... final byte 0x40-0x7e.
    csi,
    /// OSC: ESC ] ... BEL or ESC \.
    osc,
    /// DCS, SOS, PM, APC: ESC P/X/^/_ ... ESC \.
    str,
    /// ESC seen inside an OSC or string; `\` ends it.
    str_esc,
};

fn step(esc: Esc, c: u8) Esc {
    return switch (esc) {
        .ground => if (c == 0x1b) .esc else .ground,
        .esc => switch (c) {
            '[' => .csi,
            ']' => .osc,
            'P', 'X', '^', '_' => .str,
            else => .ground, // two-byte sequences: ESC 7, ESC 8, ESC M, ...
        },
        .csi => if (c >= 0x40 and c <= 0x7e) .ground else .csi,
        .osc => if (c == 0x07) .ground else if (c == 0x1b) .str_esc else .osc,
        .str => if (c == 0x1b) .str_esc else .str,
        .str_esc => if (c == '\\') .ground else if (c == 0x1b) .str_esc else .str,
    };
}

/// Whether the cursor is at the start of a row. Escape sequences, CR and
/// other non-printing controls do not move it off the row start; a printed
/// byte does, and only a newline puts it back.
pub const RowTracker = struct {
    at_bol: bool = true,
    esc: Esc = .ground,

    pub fn feed(self: *RowTracker, bytes: []const u8) void {
        for (bytes) |c| {
            if (self.esc != .ground) {
                self.esc = step(self.esc, c);
                continue;
            }
            switch (c) {
                '\n' => self.at_bol = true,
                0x1b => self.esc = .esc,
                '\r', 0x00, 0x07, 0x08, 0x7f => {}, // stays on this row's start or end
                else => self.at_bol = false, // printed bytes, tab, UTF-8
            }
        }
    }
};

/// The longest prefix of `bytes`, at most `max` long, that ends neither
/// inside a UTF-8 character nor inside an escape sequence (scanning from a
/// sequence-free start). When no such prefix exists (one sequence longer than
/// `max`), the longest prefix that does not split a UTF-8 character.
pub fn cutPoint(bytes: []const u8, max: usize) usize {
    if (bytes.len <= max) return bytes.len;
    var esc: Esc = .ground;
    var utf8_left: u3 = 0;
    var safe: usize = 0;
    for (bytes[0..max], 0..) |c, i| {
        if (esc != .ground) {
            esc = step(esc, c);
        } else if (utf8_left != 0) {
            utf8_left -= 1;
        } else if (c == 0x1b) {
            esc = .esc;
        } else if (c >= 0xc0) {
            utf8_left = if (c >= 0xf0) 3 else if (c >= 0xe0) 2 else 1;
        }
        if (esc == .ground and utf8_left == 0) safe = i + 1;
    }
    if (safe != 0) return safe;
    var cut = max;
    while (cut > 0 and bytes[cut] & 0xc0 == 0x80) cut -= 1;
    return if (cut == 0) max else cut;
}

pub fn Ring(comptime slots: usize, comptime bytes: usize) type {
    return struct {
        data: [slots][bytes]u8 = undefined,
        lens: [slots]u16 = @splat(0),
        rows: [slots]Row = @splat(.keep),
        head: usize = 0,
        count: usize = 0,
        /// Items pushed out by a full ring since the last take.
        dropped: u32 = 0,
        /// Bytes those items held.
        dropped_bytes: usize = 0,
        /// The steering-row state the last dropped marker carried: a dropped
        /// item's bytes are lost, its row change is not.
        carry: Row = .keep,

        const Self = @This();
        pub const capacity = bytes;
        pub const Item = struct { len: usize, row: Row };

        /// Copies `text` (at most `bytes` of it) in; a full ring drops its
        /// oldest item, counting it and keeping its row change.
        pub fn push(self: *Self, text: []const u8, row: Row) void {
            if (self.count == slots) {
                self.dropped +|= 1;
                self.dropped_bytes +|= self.lens[self.head];
                if (self.rows[self.head] != .keep) self.carry = self.rows[self.head];
                self.head = (self.head + 1) % slots;
                self.count -= 1;
            }
            const i = (self.head + self.count) % slots;
            const n = @min(text.len, bytes);
            @memcpy(self.data[i][0..n], text[0..n]);
            self.lens[i] = @intCast(n);
            self.rows[i] = row;
            self.count += 1;
        }

        pub fn peekLen(self: *const Self) ?usize {
            return if (self.count == 0) null else self.lens[self.head];
        }

        /// Moves the oldest item into `out` (at least its length).
        pub fn pop(self: *Self, out: []u8) ?Item {
            if (self.count == 0) return null;
            const n = self.lens[self.head];
            @memcpy(out[0..n], self.data[self.head][0..n]);
            const item: Item = .{ .len = n, .row = self.rows[self.head] };
            self.head = (self.head + 1) % slots;
            self.count -= 1;
            return item;
        }

        pub fn takeCarry(self: *Self) Row {
            defer self.carry = .keep;
            return self.carry;
        }
    };
}

test "row start survives escape sequences, CR and split sequences, not printed bytes" {
    var r: RowTracker = .{};
    r.feed("› hi\r\n\r\n");
    try std.testing.expect(r.at_bol);
    r.feed("\x1b[>4;0m"); // readline's restore sequence after a submitted prompt
    try std.testing.expect(r.at_bol);
    r.feed("\x1b[?2004h\x1b]0;title\x07\x1b7\x1b8\r");
    try std.testing.expect(r.at_bol);
    r.feed("\x1b[");
    r.feed("38;5;208"); // a sequence split across two writes
    try std.testing.expect(r.at_bol);
    r.feed("m");
    try std.testing.expect(r.at_bol and r.esc == .ground);
    r.feed("é");
    try std.testing.expect(!r.at_bol);
    r.feed("\x1b[0m\r");
    try std.testing.expect(!r.at_bol); // CR on a written row: the row still holds text
    r.feed("\n");
    try std.testing.expect(r.at_bol);
}

test "cutPoint never splits a UTF-8 character or an escape sequence" {
    try std.testing.expectEqual(@as(usize, 3), cutPoint("abc", 8));
    try std.testing.expectEqual(@as(usize, 4), cutPoint("abcdef", 4));
    try std.testing.expectEqual(@as(usize, 2), cutPoint("ab\x1b[31mcd", 5));
    try std.testing.expectEqual(@as(usize, 7), cutPoint("ab\x1b[31mcd", 7));
    try std.testing.expectEqual(@as(usize, 1), cutPoint("a→b", 3)); // → is 3 bytes
    try std.testing.expectEqual(@as(usize, 4), cutPoint("a→b", 4));
    try std.testing.expectEqual(@as(usize, 2), cutPoint("ab\x1b]0;a very long title\x07", 6));
    // One sequence longer than the limit: fall back to a UTF-8 boundary, never 0.
    try std.testing.expectEqual(@as(usize, 5), cutPoint("\x1b]0;a very long title\x07", 5));
}

test "a full ring drops the oldest item but keeps its row change" {
    var r: Ring(2, 8) = .{};
    r.push("\n", .on);
    r.push("ab", .keep);
    r.push("cd", .keep);
    try std.testing.expectEqual(@as(u32, 1), r.dropped);
    try std.testing.expectEqual(@as(usize, 1), r.dropped_bytes);
    try std.testing.expectEqual(Row.on, r.takeCarry());
    try std.testing.expectEqual(Row.keep, r.takeCarry());
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("ab", out[0..r.pop(&out).?.len]);
}
