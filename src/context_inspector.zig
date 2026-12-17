//! Read-only context details for slash commands and ACP usage_update. The
//! meter estimates the next request, not lifetime usage or a provider bill.
const std = @import("std");
const Writer = std.Io.Writer;
const ansi = @import("ansi.zig");
const savings = @import("context_savings.zig");

pub const Window = struct {
    used: u64,
    size: u64,
    compact_at: u64,

    pub fn remaining(self: Window) ?u64 {
        return if (self.size == 0) null else self.size -| self.used;
    }

    pub fn headroom(self: Window) ?u64 {
        if (self.compact_at == 0 or self.compact_at > self.size) return null;
        return self.compact_at -| self.used;
    }
};

/// Only the executing thread reads history. Use the same effective estimate
/// and provider-specific threshold as preflight, including caps and overrides.
pub fn show(root: *@import("agent.zig").Agent, out: *Writer) !void {
    try render(out, @import("term.zig").termCols(), ansi.style, .{
        .used = root.effectiveContextTokens(),
        .size = root.provider.context,
        .compact_at = root.provider.compactAt(),
    }, savings.snap(root.io));
}

/// Group exact counts instead of rounding, especially near the compact line.
fn count(buf: *[26]u8, value: u64, grouped: bool) []const u8 {
    var i: usize = buf.len;
    var n = value;
    while (true) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) return buf[i..];
        if (grouped and (buf.len - i) % 4 == 3) {
            i -= 1;
            buf[i] = ',';
        }
    }
}

const Layout = struct {
    out: *Writer,
    cols: usize,
    style: ansi.Style,

    fn row(self: Layout, label: []const u8, value: u64, unit: []const u8) !void {
        const s = self.style;
        var buf: [26]u8 = undefined;
        var text = count(&buf, value, true);
        if (text.len + unit.len > self.cols) text = count(&buf, value, false);
        const indent: []const u8 = if (self.cols >= 26) "  " else "";
        try self.out.print("{s}{s}{s}{s}", .{ indent, s.muted, label, s.reset });
        const start = indent.len + label.len;
        const width = text.len + unit.len;
        if (start + width + 1 > self.cols) {
            try self.out.writeByte('\n');
        } else {
            const end = @min(self.cols - unit.len, 28);
            const gap = @max(1, end -| (start + text.len));
            try self.out.splatByteAll(' ', gap);
        }
        try self.out.print("{s}{s}{s}", .{ s.text, text, s.muted });
        if (width > self.cols and unit.len > 0) try self.out.writeByte('\n');
        try self.out.print("{s}{s}\n", .{ unit, s.reset });
    }

    fn meter(self: Layout, m: Window) !void {
        const s = self.style;
        const left = m.remaining() orelse {
            try self.row("Used", m.used, "");
            try self.out.writeAll("Window unknown\n");
            return;
        };
        const pct: usize = @intCast(@as(u128, @min(m.used, m.size)) * 100 / m.size);
        var a: [26]u8 = undefined;
        var b: [26]u8 = undefined;
        const used = count(&a, m.used, true);
        const size = count(&b, m.size, true);
        const inline_counts = self.cols >= 28 + used.len + size.len;
        const extra = if (inline_counts) used.len + size.len + 5 else 0;
        const cells = @min(24, self.cols -| (extra + 8)); // indent, gap, 100%
        const filled = cells * pct / 100;
        try self.out.print("  {s}", .{s.accent});
        for (0..filled) |_| try self.out.writeAll("━");
        try self.out.writeAll(s.faint);
        for (filled..cells) |_| try self.out.writeAll("─");
        try self.out.print("{s}  {s}", .{ s.reset, s.bold });
        if (pct == 0 and m.used != 0) try self.out.writeAll("<1%") else try self.out.print("{d}%", .{pct});
        try self.out.writeAll(s.reset);
        if (inline_counts) {
            try self.out.print("  {s} / {s}\n", .{ used, size });
        } else {
            try self.out.writeByte('\n');
            try self.row("Used", m.used, "");
            try self.row("Window", m.size, "");
        }
        try self.row("Window left", left, "");
        if (m.headroom()) |room| {
            try self.row("Compact at", m.compact_at, "");
            try self.row("Headroom", room, "");
        }
    }
};

pub fn render(out: *Writer, cols: usize, style: ansi.Style, window: Window, totals: savings.Snapshot) !void {
    const layout: Layout = .{ .out = out, .cols = cols, .style = style };
    const caption: []const u8 = if (cols >= 29) "  ·  estimated tokens" else if (cols >= 21) " (est. tokens)" else " (est. tok)";
    try out.print("{s}Context{s}{s}{s}{s}\n", .{ style.bold, style.reset, style.muted, caption, style.reset });
    try layout.meter(window);
    // No zero placeholders for unobserved work. Never add cache hits, pruned
    // bytes and estimated tokens together or subtract them from live usage.
    if (!totals.any()) return;
    try out.print("{s}Process totals{s}\n", .{ style.bold, style.reset });
    if (totals.handleBytes != 0) try layout.row("Withheld via handles", totals.handleBytes, " B");
    if (totals.reclaimedBytes != 0) try layout.row("Reclaimed", totals.reclaimedBytes, " B");
    if (totals.repeatedReadBytes != 0) try layout.row("  incl. repeat reads", totals.repeatedReadBytes, " B");
    if (totals.compactedTokens != 0) try layout.row("Freed (est.)", totals.compactedTokens, " tokens");
    if (totals.cacheReadTokens != 0) try layout.row("Cache reported", totals.cacheReadTokens, " tokens");
}
