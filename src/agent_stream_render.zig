//! TUI-side live-stream rendering (#422): the thinking spinner
//! (spinnerTask/Start/Stop, an animated indicator while the model is silent)
//! and the live dimmed "Thinking" reasoning block (streamThinking/
//! closeThinkingBlock/toggleThinkingFold), moved verbatim out of
//! agent_stream.zig so the transport loop owns no terminal drawing. Driven by
//! TuiSink (engine_sink.zig) only, as of slice 1b — agent_ws.zig emits events
//! now instead of reaching the spinner aliases. Frontend territory:
//! term.zig/ansi.zig/anim.zig imports live here, never in engine files.
//!
//! Agent.g_spin_stop/Agent.g_spin_future are struct-level `pub var`s that stay
//! declared directly inside the Agent struct (never alias a `var`) — reached
//! here as `Agent.g_spin_stop`/`Agent.g_spin_future`.

const std = @import("std");
const Io = std.Io;

const main_mod = @import("main.zig");
const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;

const style = &@import("ansi.zig").style;

const anim = @import("anim.zig");
const tick_gate = @import("tick_gate.zig"); // #tui-tick: child ticks wait for a foreground line boundary

const terminal = @import("term.zig");
const termCols = terminal.termCols;
const termRows = terminal.termRows;
const advanceThinkingRows = terminal.advanceThinkingRows;

test {
    _ = @import("compact_status.zig");
}

/// CSI around one spinner frame. When the steer row is live, hop up one
/// line (DECSC/DECRC) so the frame never wipes the queued follow-up (#845).
pub fn spinnerFramePrefix(steer_visible: bool) []const u8 {
    return if (steer_visible)
        "\x1b7\x1b[1A\r\x1b[2K\x1b[?7l"
    else
        "\r\x1b[2K\x1b[?7l";
}

pub fn spinnerFrameSuffix(steer_visible: bool) []const u8 {
    return if (steer_visible) "\x1b[?7h\x1b8" else "\x1b[?7h";
}

pub fn spinnerStopSeq(steer_visible: bool) []const u8 {
    return if (steer_visible)
        "\x1b[?7h\x1b7\x1b[1A\r\x1b[2K\x1b8"
    else
        "\x1b[?7h\r\x1b[2K";
}

const display = @import("turn_display.zig");

pub fn spinnerTask(io: Io) void {
    spin(io, null);
}

fn spin(io: Io, sample: ?display.Live) void {
    // ADR 0388: frames go through the console under its terminal lock, the
    // same lock the steering echo lands under, and never under steerLock — a
    // frame stuck on a blocked terminal cannot stall the keystroke scanner.
    const term = @import("console.zig").installed() orelse return;
    var i: usize = 0;
    var buf: [1024]u8 = undefined;
    while (!Agent.g_spin_stop.load(.acquire)) {
        const g = term.lockTerm();
        // Clear-then-draw each frame: animations may vary in width. ?7l:
        // autowrap off so a wide spinner truncates instead of wrapping.
        const steer = g.steerRow();
        var w: Io.Writer = .fixed(&buf);
        const drew = blk: {
            w.writeAll(spinnerFramePrefix(steer)) catch break :blk false;
            if (@import("compact_status.zig").isActive()) {
                w.writeAll(@import("compact_status.zig").label) catch break :blk false;
            } else {
                anim.anims[anim.g_anim_current].frame(&w, i) catch break :blk false;
            }
            if (sample) |live| {
                // Reserve one column and the longest custom animation. The
                // default circle and compaction label both fit in 12 cells.
                const reserved: usize = if (anim.g_anim_current == 0) 13 else 34;
                display.spinner(&w, live, Io.Timestamp.now(io, .awake).toMilliseconds(), termCols() -| reserved) catch break :blk false;
            }
            w.writeAll(spinnerFrameSuffix(steer)) catch break :blk false;
            break :blk g.frame(w.buffered());
        };
        g.release();
        if (!drew) return;
        i += 1;
        const frame_ticks = @max(@as(usize, 1), @as(usize, anim.anims[anim.g_anim_current].frame_ms) / 20);
        var t: usize = 0;
        while (t < frame_ticks and !Agent.g_spin_stop.load(.acquire)) : (t += 1) {
            io.sleep(.fromMilliseconds(20), .awake) catch break;
        }
    }
    const g = term.lockTerm();
    g.clearFrame(spinnerStopSeq(g.steerRow()));
    g.release();
}

pub fn spinnerStart(self: *Agent) void {
    if (self.sub or main_mod.json_mode or !main_mod.use_color or self.out == null) return;
    if (anim.g_anim_off) return;
    if (Agent.g_spin_future != null) return;
    anim.selectSpinner(self.io);
    Agent.g_spin_stop.store(false, .release);
    Agent.g_spin_future = self.io.concurrent(spin, .{ self.io, display.active }) catch blk: {
        Agent.g_spin_stop.store(true, .release); // no spare concurrency: skip quietly
        break :blk null;
    };
}

pub fn spinnerStop(self: *Agent) void {
    if (self.sub) return; // root-only state — subs run on pool threads
    if (Agent.g_spin_future) |*f| {
        Agent.g_spin_stop.store(true, .release);
        f.await(self.io);
        Agent.g_spin_future = null;
    }
}

fn writeThinkingHeader(self: *Agent) !void {
    const w = self.out orelse return;
    const label = if (self.thinking_folded) "▶ Thinking · Ctrl+T expand" else "▼ Thinking · Ctrl+T collapse";
    try w.print("{s}{s}{s}\n{s}", .{ style.muted, label, style.reset, style.muted });
    self.thinking_rows = 0;
    self.thinking_col = 0;
    advanceThinkingRows(&self.thinking_rows, &self.thinking_col, termCols(), label);
    advanceThinkingRows(&self.thinking_rows, &self.thinking_col, termCols(), "\n");
}

/// Stream a chunk of the model's reasoning into a live, dimmed "Thinking"
/// block in the terminal, opening the block (and handing the line off from
/// the spinner) on the first chunk. Gated by /thinking; when off the block is
/// never opened and the spinner stands in for it. We track the block's
/// on-screen height as it streams so closeThinkingBlock can collapse it to a
/// one-line summary when the answer starts (#75).
pub fn streamThinking(self: *Agent, chunk: []const u8) void {
    const w = self.out orelse return;
    const start = self.thinking_text.items.len;
    var bytes: [3]u8 = undefined;
    for (chunk) |b| self.thinking_text.appendSlice(self.gpa, self.thinking_cite.byte(b, &bytes)) catch return;
    const visible = self.thinking_text.items[start..];
    if (visible.len == 0) return;
    if (!self.thinking_open) {
        self.spinnerStop();
        self.thinking_overflow = false;
        writeThinkingHeader(self) catch return;
        self.thinking_open = true;
        main_mod.g_thinking_open.store(true, .monotonic);
        // The block owns every row below this one and collapses them by cursor
        // math — a child's tick printed inside it would be erased with the
        // block (or shift the erase onto real output). Hold until it closes.
        tick_gate.hold();
        @import("console.zig").setHold(.thinking, true); // ADR 0388: no notice inside rows the collapse rewinds
    }
    if (self.thinking_folded) return; // folded: buffer only, don't draw the live block
    w.writeAll(visible) catch return;
    w.flush() catch return;
    advanceThinkingRows(&self.thinking_rows, &self.thinking_col, termCols(), visible);
    if (self.thinking_rows + 1 >= termRows()) self.thinking_overflow = true;
}

/// Close an open "Thinking" block. If it still fits on screen, collapse it in
/// place to a one-line "Thought" summary (#75); if it has scrolled off
/// (overflow) leave the reasoning and just append the summary, so we never
/// erase the user's earlier output. Runs on the reasoning->answer transition
/// and at stream end.
pub fn closeThinkingBlock(self: *Agent) void {
    const tail = self.thinking_cite.finish();
    if (!self.thinking_open) return;
    if (tail.len != 0) {
        self.thinking_text.appendSlice(self.gpa, tail) catch {};
        if (!self.thinking_folded) if (self.out) |w| {
            w.writeAll(tail) catch {};
            advanceThinkingRows(&self.thinking_rows, &self.thinking_col, termCols(), tail);
        };
    }
    self.thinking_open = false;
    defer @import("console.zig").setHold(.thinking, false); // after the collapse below
    main_mod.g_thinking_open.store(false, .monotonic);
    self.thinking_folded = false;
    const w = self.out orelse return;
    if (!self.thinking_overflow and self.thinking_rows >= 1 and main_mod.use_color) {
        w.print("\x1b[{d}F\x1b[0J{s}✓ Thought{s}\n\n", .{ self.thinking_rows, style.dim, style.reset }) catch return;
    } else {
        w.print("{s}\n{s}✓ Thought{s}\n\n", .{ style.reset, style.dim, style.reset }) catch return;
    }
    w.flush() catch return;
    _ = tick_gate.setLineStart(true); // both branches end at column 0 — held ticks land here (#tui-tick)
}

/// Ctrl-T: fold/unfold the live "Thinking" block in place (#92/#85). Only
/// acts on an open, on-screen block; folding erases it to a one-line marker,
/// unfolding re-streams the buffered reasoning. Cursor math mirrors
/// closeThinkingBlock (erase `thinking_rows` lines up, clear to end).
pub fn toggleThinkingFold(self: *Agent) void {
    if (!self.thinking_open or self.thinking_overflow or !main_mod.use_color) return;
    const w = self.out orelse return;
    w.print("\x1b[{d}F\x1b[0J", .{self.thinking_rows}) catch return;
    self.thinking_folded = !self.thinking_folded;
    writeThinkingHeader(self) catch return;
    if (!self.thinking_folded) {
        w.writeAll(self.thinking_text.items) catch return;
        advanceThinkingRows(&self.thinking_rows, &self.thinking_col, termCols(), self.thinking_text.items);
        if (self.thinking_rows + 1 >= termRows()) self.thinking_overflow = true;
    }
    w.flush() catch return;
}

test "a live steer row hops the spinner up one line instead of freezing (#845)" {
    const hop = spinnerFramePrefix(true);
    try std.testing.expect(std.mem.indexOf(u8, hop, "\x1b7") != null);
    try std.testing.expect(std.mem.indexOf(u8, hop, "\x1b[1A") != null);
    try std.testing.expect(std.mem.startsWith(u8, hop, "\x1b7"));
    try std.testing.expectEqualStrings("\x1b[?7h\x1b8", spinnerFrameSuffix(true));
    try std.testing.expect(std.mem.indexOf(u8, spinnerStopSeq(true), "\x1b[1A") != null);
}

test "without a steer row the spinner still redraws in place (#845)" {
    try std.testing.expectEqualStrings("\r\x1b[2K\x1b[?7l", spinnerFramePrefix(false));
    try std.testing.expectEqualStrings("\x1b[?7h", spinnerFrameSuffix(false));
    try std.testing.expectEqualStrings("\x1b[?7h\r\x1b[2K", spinnerStopSeq(false));
}
