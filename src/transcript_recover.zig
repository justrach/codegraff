//! Tardigrade `Checkpoint + Suffix == Full Replay` recovery (`atomCheckpoint.qnt`),
//! bounded. When `beforeToolBatch` flushed the user prompt and the assistant's
//! tool-call proposal to the transcript and the process died before
//! `.session.json` caught up, the uncommitted suffix is replayed onto the saved
//! history so `history_wire.prepare` can synthesize crash-tail tool results.
//!
//! MEMORY. One streaming pass over the generation (transcript_scan's fixed
//! buffer) keeps only the positions and digests of the last `max_suffix + 1`
//! lines — a constant ring — and the saved history's last message is digested
//! without being serialized into memory. Only the suffix lines that are
//! actually replayed are loaded, one at a time, each up to
//! `transcript_scan.max_parse_line_bytes`; their parsed values are the output.
//!
//! Every way recovery does not happen is a named `Outcome`, never a bare
//! return: "nothing was pending", "the file is too big to read" and "the file
//! is missing" used to be the same silence.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const scan = @import("transcript_scan.zig");

/// The longest uncommitted suffix replayed: one turn's prompt and tool batch,
/// not a history. Longer means the session file is far behind the transcript,
/// and replaying it would be a resume, not a crash repair.
pub const max_suffix = 32;

pub const Outcome = enum {
    /// The suffix was appended to the saved history.
    recovered,
    /// No transcript at this path (a session that never wrote one).
    missing,
    unreadable,
    /// The transcript has no lines.
    empty,
    /// A crash mid-append left a partial final line; nothing is replayed past it.
    torn_tail,
    /// The last line is not an assistant tool-call proposal: no batch was pending.
    no_pending_tool_call,
    /// The last line is already the session file's last message.
    already_saved,
    /// The session file's last message is nowhere in the transcript.
    anchor_missing,
    /// More than `max_suffix` lines follow it (or the history is empty and the
    /// transcript is longer than that).
    suffix_too_long,
    /// A line that must be parsed is longer than `max_parse_line_bytes`.
    line_too_long,
    /// A line that must be parsed is not JSON.
    unparseable,
    out_of_memory,
};

const Ring = struct {
    items: [max_suffix + 1]scan.Line = undefined,
    count: usize = 0, // non-empty complete lines seen
    anchor: ?u64,
    last_anchor: usize = 0, // count at the latest line matching the anchor; 0 = none
    torn: bool = false,

    fn visit(self: *Ring, line: scan.Line) void {
        if (!line.complete) {
            if (!line.empty) self.torn = true;
            return;
        }
        if (line.empty) return; // never written by the writer; the old reader skipped them too
        self.items[self.count % self.items.len] = line;
        self.count += 1;
        if (self.anchor) |a| if (line.digest == a) {
            self.last_anchor = self.count;
        };
    }

    /// The `k`-th line counting from 1 (k > count - items.len).
    fn at(self: *const Ring, k: usize) scan.Line {
        return self.items[(k - 1) % self.items.len];
    }
};

pub fn fromPath(io: Io, dir: Io.Dir, arena: Allocator, path: []const u8, msgs: *std.json.Array) Outcome {
    var ring: Ring = .{ .anchor = null };
    if (msgs.items.len > 0) ring.anchor = scan.digestValue(msgs.items[msgs.items.len - 1]) orelse return .unparseable;
    _ = scan.scan(io, dir, path, 0, 1, &ring, Ring.visit) catch |err| return switch (err) {
        error.Missing => .missing,
        error.Unreadable => .unreadable,
    };
    if (ring.torn) return .torn_tail;
    if (ring.count == 0) return .empty;

    const last = ring.at(ring.count);
    const last_val = parseLine(io, dir, arena, path, last) catch |err| return outcomeOf(err);
    if (!@import("session_transcript.zig").isAssistantToolCallItem(last_val)) return .no_pending_tool_call;

    var first: usize = 1; // first line of the suffix, counted from 1
    if (ring.anchor != null) {
        if (ring.last_anchor == ring.count) return .already_saved;
        if (ring.last_anchor == 0) return .anchor_missing;
        first = ring.last_anchor + 1;
    }
    if (ring.count - first + 1 > max_suffix) return .suffix_too_long;

    // Parse every line before appending any: a failure part-way must not leave
    // half a suffix on the saved history.
    var parsed: std.ArrayList(Value) = .empty;
    var k = first;
    while (k < ring.count) : (k += 1) {
        const v = parseLine(io, dir, arena, path, ring.at(k)) catch |err| return outcomeOf(err);
        parsed.append(arena, v) catch return .out_of_memory;
    }
    parsed.append(arena, last_val) catch return .out_of_memory;
    msgs.ensureUnusedCapacity(parsed.items.len) catch return .out_of_memory;
    for (parsed.items) |v| msgs.appendAssumeCapacity(v);
    return .recovered;
}

const ParseError = scan.ReadLineError || error{Unparseable};

/// One line, read into a transient buffer and parsed into `arena`. The raw
/// bytes never touch `arena`: they are freed once parsed.
fn parseLine(io: Io, dir: Io.Dir, arena: Allocator, path: []const u8, line: scan.Line) ParseError!Value {
    const raw = try scan.readLine(io, dir, std.heap.page_allocator, path, line);
    defer std.heap.page_allocator.free(raw);
    const text = std.mem.trimEnd(u8, raw, "\r");
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always }) catch |err|
        if (err == error.OutOfMemory) error.OutOfMemory else error.Unparseable;
}

fn outcomeOf(err: ParseError) Outcome {
    return switch (err) {
        error.Missing => .missing,
        error.Unreadable => .unreadable,
        error.LineTooLong => .line_too_long,
        error.OutOfMemory => .out_of_memory,
        error.Unparseable => .unparseable,
    };
}
