//! Question-focused excerpts of an already-authorized read result.
const std = @import("std");

const max_source = 256 * 1024;
const max_output = 64 * 1024;
const max_tokens = 32;
const max_windows = 8;
const Line = struct { start: usize, end: usize, score: usize = 0 };
const Window = struct { start: usize, end: usize, score: usize };

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn generic(s: []const u8) bool {
    const words = [_][]const u8{ "the", "and", "for", "that", "this", "with", "from", "what", "where", "when", "which", "how", "does", "are", "was", "have", "has", "into", "about", "code", "file", "source", "function", "functions", "find", "show", "explain", "please", "implementation", "uses", "used", "using", "return", "value", "line", "lines", "result", "read", "write", "const", "pub", "var" };
    for (words) |w| if (std.ascii.eqlIgnoreCase(s, w)) return true;
    return false;
}

fn tokens(question: []const u8, out: *[max_tokens][]const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    const q = question[0..@min(question.len, 8192)];
    while (i < q.len and n < out.len) {
        if (!wordChar(q[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < q.len and wordChar(q[i])) : (i += 1) {}
        const t = q[start..i];
        if (t.len < 3 or t.len > 96 or generic(t)) continue;
        var duplicate = false;
        for (out[0..n]) |prev| if (std.ascii.eqlIgnoreCase(prev, t)) {
            duplicate = true;
            break;
        };
        if (!duplicate) {
            out[n] = t;
            n += 1;
        }
    }
    return n;
}

fn scoreLine(line: []const u8, terms: []const []const u8) usize {
    var score: usize = 0;
    var i: usize = 0;
    var seen: u32 = 0;
    while (i < line.len) {
        if (!wordChar(line[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < line.len and wordChar(line[i])) : (i += 1) {}
        const word = line[start..i];
        for (terms, 0..) |term, j| {
            const bit = @as(u32, 1) << @intCast(j);
            if (seen & bit == 0 and std.ascii.eqlIgnoreCase(word, term)) {
                seen |= bit;
                score += if (term.len >= 8) 4 else 2;
            }
        }
    }
    // A matching declaration is usually a better entry point than a call.
    if (score > 0 and (std.mem.indexOf(u8, line, "fn ") != null or
        std.mem.indexOf(u8, line, "def ") != null or
        std.mem.indexOf(u8, line, "class ") != null or
        std.mem.indexOf(u8, line, "function ") != null)) score += 2;
    return score;
}

/// Returns labeled, exact numbered source lines within `limit` bytes, or null
/// when no useful excerpt fits. Memory belongs to `a`; this never reads files.
/// Inputs over 256 KiB, invalid UTF-8, and allocation failures return null.
pub fn excerpts(a: std.mem.Allocator, source: []const u8, question: []const u8, limit: usize) ?[]const u8 {
    if (source.len == 0 or source.len > max_source or limit < 32 or !std.unicode.utf8ValidateSlice(source)) return null;
    var terms: [max_tokens][]const u8 = undefined;
    const term_count = tokens(question, &terms);
    if (term_count == 0) return null;
    var count: usize = 0;
    for (source) |c| {
        if (c == '\n') count += 1;
    }
    if (source[source.len - 1] != '\n') count += 1;
    if (count > 8192) return null; // a newline-heavy file must not allocate megabytes of line metadata
    const lines = a.alloc(Line, count) catch return null;
    defer a.free(lines);
    var start: usize = 0;
    var n: usize = 0;
    while (start < source.len) {
        const end = if (std.mem.indexOfScalar(u8, source[start..], '\n')) |off| start + off else source.len;
        lines[n] = .{ .start = start, .end = end, .score = scoreLine(source[start..end], terms[0..term_count]) };
        n += 1;
        start = if (end < source.len) end + 1 else end;
    }
    var windows: [max_windows]Window = undefined;
    var used: usize = 0;
    while (used < max_windows) {
        var best: usize = 0;
        var best_score: usize = 0;
        for (lines, 0..) |line, idx| {
            if (line.score <= best_score) continue;
            var covered = false;
            for (windows[0..used]) |w| if (idx >= w.start and idx < w.end) {
                covered = true;
                break;
            };
            if (!covered) {
                best = idx;
                best_score = line.score;
            }
        }
        if (best_score == 0) break;
        windows[used] = .{ .start = best -| 2, .end = @min(n, best + 9), .score = best_score };
        used += 1;
    }
    if (used == 0) return null;
    // Merge overlapping windows before rendering, retaining relevance order.
    var i: usize = 0;
    while (i < used) : (i += 1) {
        var j = i + 1;
        while (j < used) {
            if (windows[i].start <= windows[j].end and windows[j].start <= windows[i].end) {
                windows[i].start = @min(windows[i].start, windows[j].start);
                windows[i].end = @max(windows[i].end, windows[j].end);
                used -= 1;
                windows[j] = windows[used];
                // The enlarged interval can overlap a previously examined window.
                j = i + 1;
            } else j += 1;
        }
    }
    const cap = @min(limit, max_output);
    const out = a.alloc(u8, cap) catch return null;
    const header = "[question-focused excerpts; line numbers refer to source]\n";
    if (header.len > cap) {
        a.free(out);
        return null;
    }
    @memcpy(out[0..header.len], header);
    var pos: usize = header.len;
    var emitted: usize = 0;
    for (windows[0..used]) |w| {
        // Do not allow a large first window to consume all available space.
        const allowance = @max(@as(usize, 1), (cap - header.len) / used);
        const window_start = pos;
        for (w.start..w.end) |idx| {
            var prefix_buf: [32]u8 = undefined;
            const prefix = std.fmt.bufPrint(&prefix_buf, "{d}: ", .{idx + 1}) catch unreachable;
            const text = source[lines[idx].start..lines[idx].end];
            const need = prefix.len + text.len + 1;
            if (need > cap - pos or need > allowance -| (pos - window_start)) continue;
            @memcpy(out[pos..][0..prefix.len], prefix);
            pos += prefix.len;
            @memcpy(out[pos..][0..text.len], text);
            pos += text.len;
            out[pos] = '\n';
            pos += 1;
            emitted += 1;
        }
    }
    if (emitted == 0) {
        a.free(out);
        return null;
    }
    return a.realloc(out, pos) catch {
        a.free(out);
        return null;
    };
}

test "focused windows contain exact relevant bodies and respect byte cap" {
    const src = "intro\nfn orbit_engine() {\n  ignite();\n  coast();\n}\n\n" ++
        "unrelated\nunrelated\nunrelated\nunrelated\nunrelated\nunrelated\nunrelated\nunrelated\nunrelated\nunrelated\n" ++
        "def lunar_sensor():\n    calibrate()\n    return signal\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = excerpts(arena.allocator(), src, "Explain orbit_engine and lunar_sensor", 512).?;
    try std.testing.expect(std.mem.indexOf(u8, out, "2: fn orbit_engine() {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "3:   ignite();") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "def lunar_sensor():") != null);
    try std.testing.expect(out.len <= 512);
    const small = excerpts(arena.allocator(), src, "orbit_engine", 100);
    if (small) |s| try std.testing.expect(s.len <= 100);
}

test "generic questions, absent identifiers, invalid UTF-8 and tiny budgets return null" {
    const a = std.testing.allocator;
    try std.testing.expect(excerpts(a, "fn alpha() {}\n", "show the code and explain the function", 200) == null);
    try std.testing.expect(excerpts(a, "fn alpha() {}\n", "zebra", 200) == null);
    try std.testing.expect(excerpts(a, "alpha\xff", "alpha", 200) == null);
    try std.testing.expect(excerpts(a, "alpha", "alpha", 10) == null);
}
