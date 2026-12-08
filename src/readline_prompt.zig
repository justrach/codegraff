//! Where the prompt editor's input starts (the DSR query), and the notices
//! that arrive while an empty prompt waits (ADR 0388). Split out of
//! readline.zig, which is at the 600-line ceiling.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const terminal = @import("term.zig");
const tty = terminal.tty;
const input_util = @import("input_util.zig");
const console = @import("console.zig");
const Agent = @import("agent.zig").Agent;

/// Ask the terminal (DSR 6) where input starts. Returns the 1-based column;
/// typed-ahead text bytes that race the reply land in `pending` for replay.
pub fn queryCol(out: *Io.Writer, in: *Io.Reader, gpa: Allocator, pending: *std.ArrayList(u8)) usize {
    out.writeAll("\x1b[6n") catch {};
    out.flush() catch {};
    var esc: [16]u8 = undefined;
    var n: usize = 0;
    var in_esc = false;
    while (true) {
        // A local terminal answers DSR in a few milliseconds. Do not hold
        // every prompt for 500ms when a multiplexer drops/delays it: the
        // main loop's CSI 'R' arm adopts a late reply without losing layout.
        if (tty.pendingBytes() == 0 and in.buffered().len == 0 and !terminal.inputPendingTimed(20)) return 1;
        // #396: a byte landing in this 20ms window while we are in the
        // background used to reach a bare blocking read → SIGTTIN → stopped.
        const b = input_util.editByte(in) orelse return 1;
        if (!in_esc) {
            if (b == 0x1b) {
                in_esc = true;
                n = 0;
                continue;
            }
            pending.append(gpa, input_util.typeAheadByte(b)) catch {}; // #364: a canonical-mode Ctrl-D reaches us as NUL on Linux
            if (pending.items.len > 64) return 1;
            continue;
        }
        if (n == 0 and b != '[') { // Alt-chord typed ahead: drop it
            in_esc = false;
            continue;
        }
        if (n < esc.len) {
            esc[n] = b;
            n += 1;
        }
        if (n >= 2 and b >= 0x40 and b <= 0x7e) { // CSI final byte
            if (b == 'R') return input_util.parseDsrCol(esc[0..n]) orelse 1; // the reply: ESC [ row ; col R
            in_esc = false; // some other CSI typed ahead — drop it
            n = 0;
        }
    }
}

/// Notices queued while the prompt owns the rows below the cursor. With an
/// empty input row, the editor clears that row, prints them, and draws a
/// fresh prompt under them; the old prompt's upper rows stay in scrollback.
/// At most one redraw every `min_gap_ms`, so a chatty background job cannot
/// make the prompt scroll; a partly typed line is never touched (its
/// notices wait for Enter).
pub const Notices = struct {
    last_ms: i64 = 0,

    pub const min_gap_ms = 5000;

    pub fn deliver(self: *Notices, root: *Agent, out: *Io.Writer, prompt_text: ?[]const u8, own_row: bool, rstate: *input_util.LineRender) void {
        if (!console.hasPendingLines()) return;
        const now = Io.Timestamp.now(root.io, .awake).toMilliseconds();
        if (self.last_ms != 0 and now - self.last_ms < min_gap_ms) return;
        self.last_ms = now;
        out.writeAll("\r\x1b[2K") catch return;
        console.writePendingLines(out);
        if (prompt_text) |text| out.writeAll(text) catch {} else root.prompt() catch {};
        if (own_row) out.writeAll("\r\n") catch {};
        out.flush() catch {};
        rstate.* = .{};
    }
};
