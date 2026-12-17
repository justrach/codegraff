//! Line REPL result rows. A run lasts only through consecutive, already
//! announced siblings in runTools' synchronous result loop. The execution
//! batch brackets close *before* that loop, so they cannot delimit a run.
const std = @import("std");
const Io = std.Io;
const style = &@import("ansi.zig").style;
const label = @import("agent_tool_label.zig");
const disclosure = @import("line_repl_disclosure.zig");
const cellWidth = @import("repl_markdown.zig").codepointWidth;

// #440: keep a spill or truncation visible, even in a run of routine reads.
const handle_marker = "[tool result handle: ";
const truncated_marker = "[tool result truncated to ";

fn spillBadge(all: []const u8, buf: []u8) []const u8 {
    const truncated = std.mem.startsWith(u8, all, truncated_marker);
    const start = if (truncated) blk: {
        const split = " bytes: ";
        break :blk (std.mem.indexOf(u8, all, split) orelse return "") + split.len;
    } else handle_marker.len;
    const rest = all[start..];
    const end = std.mem.indexOf(u8, rest, if (truncated) " bytes total" else " bytes") orelse return "";
    const bytes = std.fmt.parseInt(usize, rest[0..end], 10) catch return "";
    const kib = @as(f64, @floatFromInt(bytes)) / 1024.0;
    return if (truncated)
        std.fmt.bufPrint(buf, "{s}⇠ {d:.1} KiB lost{s}", .{ style.yellow, kib, style.reset }) catch ""
    else
        std.fmt.bufPrint(buf, "{s}⇢ {d:.1} KiB handle{s}", .{ style.accent, kib, style.reset }) catch "";
}

const Preview = struct { text: []const u8 = "", clipped: bool = false, spilled: bool = false, badge: []const u8 = "" };

pub fn preview(name: []const u8, all: []const u8, buf: []u8) Preview {
    if (std.mem.startsWith(u8, all, handle_marker) or std.mem.startsWith(u8, all, truncated_marker))
        return .{ .spilled = true, .badge = spillBadge(all, buf) };
    const raw = label.interpret(name, all, buf);
    if (raw.len > label.result_preview_bytes) return .{ .text = @import("util.zig").utf8Prefix(raw, label.result_preview_bytes), .clipped = true };
    return .{ .text = raw };
}

pub const Row = struct {
    prefix: []const u8,
    mark: []const u8,
    color: []const u8,
    verb: []const u8,
    detail: []const u8,
    shown: []const u8,
    clipped: bool,
    timing: []const u8,
    badge: []const u8,

    fn write(row: Row, w: *Io.Writer, disclosed: bool) !void {
        try w.print("{s}{s}{s}{s} {s}", .{ row.prefix, row.color, row.mark, style.reset, row.verb });
        if (row.detail.len > 0) try w.print("  {s}", .{row.detail});
        try w.print("{s}{s}{s}", .{ style.dim, row.timing, style.reset });
        if (row.badge.len > 0) try w.print(" {s}", .{row.badge});
        if (row.shown.len > 0) try w.print("  {s}{s}{s}{s}", .{ style.dim, row.shown, if (row.clipped) "…" else "", style.reset });
        if (disclosed) try w.print("  {s}↵ raw{s}", .{ style.dim, style.reset });
        try w.writeByte('\n');
        try w.flush();
    }
};

pub const Group = struct {
    kind: ?label.Family = null,
    count: usize = 0,
    disclosed: bool = false,
    // Verb/detail slices belong to the label slots, stable until the next
    // announcement. Copy the preview: it can point to a result or stack.
    first: Row = undefined,
    preview: [label.result_preview_bytes]u8 = undefined,
    samples: [3][]const u8 = undefined,
    prefix: []const u8 = "",

    pub fn flush(g: *Group, w: *Io.Writer) void {
        if (g.count == 0) return;
        defer g.* = .{};
        if (g.count == 1) return g.first.write(w, g.disclosed) catch return;
        summary(w, @import("term.zig").termCols(), g.prefix, g.kind.?, g.count, &g.samples, g.disclosed) catch return;
    }

    /// A one-line result that normally needs no disclosure becomes hidden
    /// only once a second sibling succeeds. Save it before that sibling so
    /// Enter still walks individual results newest first. On allocation
    /// failure, keep the original row instead of hiding the preview.
    pub fn present(g: *Group, io: Io, w: *Io.Writer, row: Row, all: []const u8, kind: ?label.Family, more: bool) void {
        if (g.kind != kind) g.flush(w);
        if (kind != null and (more or g.count > 0)) {
            if (g.count == 1 and !g.disclosed and g.first.shown.len > 0) {
                g.disclosed = disclosure.record(io, g.first.verb, g.first.detail, g.first.shown, "");
                if (!g.disclosed) g.flush(w);
            }
            const shown = if (g.count == 0) row.shown else "";
            const hidden = disclosure.record(io, row.verb, row.detail, all, shown);
            if (!hidden and !std.mem.eql(u8, all, shown) and all.len != 0) {
                g.flush(w);
                return row.write(w, false) catch return;
            }
            if (g.count == 0) {
                g.kind = kind;
                g.first = row;
                @memcpy(g.preview[0..row.shown.len], row.shown);
                g.first.shown = g.preview[0..row.shown.len];
            }
            if (g.count < g.samples.len) g.samples[g.count] = row.detail;
            g.count += 1;
            g.prefix = row.prefix;
            g.disclosed = g.disclosed or hidden;
            if (!more) g.flush(w);
            return;
        }
        const disclosed = disclosure.record(io, row.verb, row.detail, all, row.shown);
        row.write(w, disclosed) catch return;
    }
};

/// Samples are optional. Omit a whole name rather than cut a codepoint or
/// allow a tool argument to introduce controls, padding or another row.
fn sampleWidth(s: []const u8) ?usize {
    if (s.len == 0) return null;
    var it = (std.unicode.Utf8View.init(s) catch return null).iterator();
    var width: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return null;
        width += cellWidth(cp);
    }
    return width;
}

/// Leave a spare cell at the right edge. Prioritize the count and disclosure
/// over names, then shorten the chrome itself in exceptionally narrow panes.
pub fn summary(w: *Io.Writer, cols: usize, prefix: []const u8, kind: label.Family, count: usize, samples: []const []const u8, disclosed: bool) !void {
    const avail = cols -| 1;
    var buf: [40]u8 = undefined;
    const title = try std.fmt.bufPrint(&buf, "{d} {s}", .{ count, @tagName(kind) });
    const head = (sampleWidth(prefix) orelse 0) + 2 + title.len;
    const hint: usize = if (disclosed) 7 else 0;
    if (head + hint > avail) {
        const digits = label.firstToken(title);
        const short = title.len + @as(usize, if (disclosed) 2 else 0) > avail;
        const text = if (short) digits else title;
        if (text.len <= avail) try w.writeAll(text);
        if (disclosed and text.len + 2 <= avail) try w.print(" {s}↵{s}", .{ style.dim, style.reset });
    } else {
        try w.print("{s}{s}✓{s} {s}", .{ prefix, style.green, style.reset, title });
        var room = avail - head - hint;
        var shown: usize = 0;
        for (samples[0..@min(count, samples.len)]) |detail| {
            const name = switch (kind) {
                .reads => std.fs.path.basename(detail),
                .lookups => std.mem.trimStart(u8, detail[label.firstToken(detail).len..], " \t"),
            };
            const width = sampleWidth(name) orelse break;
            if (width + 2 > room) break;
            try w.print("{s}{s}{s}{s}", .{ style.muted, if (shown == 0) "  " else ", ", name, style.reset });
            shown += 1;
            room -= width + 2;
        }
        if (shown > 0 and shown < count) {
            var extra: [24]u8 = undefined;
            const more = try std.fmt.bufPrint(&extra, " +{d}", .{count - shown});
            if (more.len <= room) try w.print("{s}{s}{s}", .{ style.dim, more, style.reset });
        }
        if (disclosed) try w.print("  {s}↵ raw{s}", .{ style.dim, style.reset });
    }
    try w.writeByte('\n');
    try w.flush();
}
