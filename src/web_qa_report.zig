//! What `web_qa` tells the model about a rendered page (ADR 0422): problems
//! first, then the visual vocabulary in use, then the selectors it asked for.
//! A finding already listed at an earlier viewport is counted, not repeated.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Report = struct {
    w: *Io.Writer,
    arena: std.mem.Allocator,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    pub fn viewport(self: *Report, vp: ObjectMap) !void {
        try self.w.print("\n## Viewport {s}\n", .{str(vp.get("viewport"))});
        const phone = flag(vp.get("phone"));
        if (vp.get("audit")) |aud| if (aud == .object) try self.audit(aud.object, phone);
        try self.list("Console errors", vp.get("consoleErrors"));
        try self.list("Uncaught page errors", vp.get("pageErrors"));
        try self.list("Failed requests", vp.get("failedRequests"));
        try self.list("Console warnings", vp.get("consoleWarnings"));
        const page = int(vp.get("pageHeight"));
        const got = int(vp.get("capturedHeight"));
        if (got > 0 and got < page) try self.w.print("The screenshots cover the first {d}px of a {d}px page.\n", .{ got, page });
    }

    fn audit(self: *Report, aud: ObjectMap, phone: bool) !void {
        const w = self.w;
        const title = str(aud.get("title"));
        if (title.len > 0) try w.print("Title: {s}\n", .{title});
        const iw = int(aud.get("innerWidth"));
        try w.print("Dimensions: viewport {d}x{d}, scroll {d}x{d}, horizontal_overflow={s}\n", .{
            iw,                           int(aud.get("innerHeight")),                     int(aud.get("scrollWidth")),
            int(aud.get("scrollHeight")), if (flag(aud.get("overflowX"))) "YES" else "no",
        });
        if (phone and !flag(aud.get("viewportMeta")))
            try w.print("No <meta name=\"viewport\" content=\"width=device-width\">: a phone lays this page out {d}px wide and shrinks it to fit.\n", .{iw});
        if (items(aud.get("overflowOffenders"))) |rows| if (rows.len > 0) {
            try w.writeAll("Overflow offenders:\n");
            for (rows) |it| if (it == .object) try w.print("  - {s}: right={d}px (+{d}px overflow, width={d}px)\n", .{
                str(it.object.get("selector")), int(it.object.get("right")), int(it.object.get("overflowPx")), int(it.object.get("width")),
            });
        };
        try self.list("Broken images", aud.get("brokenImages"));
        const missing_alt = int(aud.get("missingAlt"));
        if (missing_alt > 0) try w.print("Images missing alt: {d}\n", .{missing_alt});
        try self.list("Fonts that did not load as asked", aud.get("fontFallbacks"));
        try self.list("Text below WCAG AA contrast", aud.get("lowContrast"));
        const low = int(aud.get("lowContrastTotal"));
        if (low > 8) try w.print("  … {d} such styles in all\n", .{low});
        const unjudged = int(aud.get("contrastSkipped"));
        if (unjudged > 0) try w.print("Contrast not measured for {d} text element(s) over images, gradients, overlaps or in SVG: judge them in the screenshot.\n", .{unjudged});
        try self.list("Clipped text", aud.get("clippedText"));
        try self.list("Crowded tap targets under 24px", aud.get("smallTargets"));
        try self.list("Unlabeled interactive controls", aud.get("unlabeledInteractive"));
        try self.list("Heading order", aud.get("headingIssues"));
        const hidden = int(aud.get("hiddenByOpacity"));
        if (hidden > 0) try w.print("Text still at opacity 0: {d} element(s). full_page scrolls the page first, so reveal-on-scroll content shows.\n", .{hidden});
        if (flag(aud.get("motionUnguarded"))) try self.once("The page animates and has no prefers-reduced-motion rule.\n");
        const other = str(aud.get("otherScheme"));
        if (other.len > 0) try self.once(try std.fmt.allocPrint(self.arena, "The page also has {s}-scheme styles, not shown here: run again with color_scheme \"{s}\".\n", .{ other, other }));
        try self.joined("Headings", aud.get("headings"));
        if (aud.get("inventory")) |inv| if (inv == .object) {
            try self.tally("Font families", inv.object.get("families"));
            try self.tally("Font sizes", inv.object.get("sizes"));
            try self.tally("Text colors", inv.object.get("text"));
            try self.tally("Backgrounds", inv.object.get("backgrounds"));
            try self.tally("Corner radii", inv.object.get("radii"));
        };
        if (items(aud.get("selectorStyles"))) |rows| if (rows.len > 0) {
            try w.writeAll("Selectors:\n");
            for (rows) |row| if (row == .object) try self.selector(row.object);
        };
    }

    fn selector(self: *Report, row: ObjectMap) !void {
        const sel = str(row.get("selector"));
        const problem = str(row.get("error"));
        // Not "0 matches": the model would go looking for a missing element.
        if (problem.len > 0) return self.w.print("  - `{s}`: not a usable selector ({s})\n", .{ sel, problem });
        const count = int(row.get("count"));
        if (count == 0) return self.w.print("  - `{s}`: 0 matches\n", .{sel});
        const styles = try std.json.Stringify.valueAlloc(self.arena, row.get("styles") orelse .null, .{});
        const rect = try std.json.Stringify.valueAlloc(self.arena, row.get("rect") orelse .null, .{});
        try self.w.print("  - `{s}` ({d} match(es), visible={}, rect={s}): {s}\n", .{ sel, count, flag(row.get("visible")), rect, styles });
    }

    fn once(self: *Report, line: []const u8) !void {
        if ((try self.seen.getOrPut(self.arena, line)).found_existing) return;
        try self.w.writeAll(line);
    }

    fn list(self: *Report, label: []const u8, value: ?Value) !void {
        const rows = items(value) orelse return;
        var fresh: usize = 0;
        var repeated: usize = 0;
        for (rows) |row| if (row == .string) {
            const key = try std.fmt.allocPrint(self.arena, "{s}\x00{s}", .{ label, row.string });
            if ((try self.seen.getOrPut(self.arena, key)).found_existing) {
                repeated += 1;
                continue;
            }
            if (fresh == 0) try self.w.print("{s}:\n", .{label});
            fresh += 1;
            try self.w.print("  - {s}\n", .{row.string});
        };
        if (repeated > 0) try self.w.print("{s}: {d} already listed above\n", .{ label, repeated });
    }

    fn joined(self: *Report, label: []const u8, value: ?Value) !void {
        const rows = items(value) orelse return;
        if (rows.len == 0) return;
        var aw: Io.Writer.Allocating = .init(self.arena);
        try aw.writer.print("{s}: ", .{label});
        for (rows, 0..) |row, i| if (row == .string) try aw.writer.print("{s}{s}", .{ if (i > 0) " | " else "", row.string });
        try aw.writer.writeByte('\n');
        try self.once(aw.written());
    }

    fn tally(self: *Report, label: []const u8, value: ?Value) !void {
        const v = value orelse return;
        if (v != .object) return;
        const distinct = int(v.object.get("distinct"));
        if (distinct == 0) return;
        try self.joined(try std.fmt.allocPrint(self.arena, "{s} ({d})", .{ label, distinct }), v.object.get("top"));
    }
};

fn str(v: ?Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}

fn flag(v: ?Value) bool {
    const x = v orelse return false;
    return x == .bool and x.bool;
}

fn items(v: ?Value) ?[]const Value {
    const x = v orelse return null;
    return if (x == .array) x.array.items else null;
}

fn int(v: ?Value) i64 {
    return switch (v orelse .null) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

test "web_qa report: problems are named, a bad selector is not \"0 matches\", repeats are counted (ADR 0422)" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const vp = try std.json.parseFromSliceLeaky(Value, a,
        \\{"viewport":"390x844","phone":true,"pageHeight":9000,"capturedHeight":4800,"audit":{"innerWidth":980,"viewportMeta":false,
        \\"lowContrast":["p.faint \"Pale\" 2.32:1, needs 4.5:1"],"headingIssues":["no h1"],"fontFallbacks":["h1 asks for \"Grotesk\" but renders in Helvetica"],
        \\"otherScheme":"dark","inventory":{"sizes":{"distinct":9,"top":["16px x4","15px x2"]}},
        \\"selectorStyles":[{"selector":"a[[","error":"not a valid selector"},{"selector":".gone","count":0}]}}
    , .{});
    var aw: Io.Writer.Allocating = .init(a);
    var report: Report = .{ .w = &aw.writer, .arena = a };
    try report.viewport(vp.object);
    const first = try a.dupe(u8, aw.written());
    for ([_][]const u8{
        "lays this page out 980px wide",       "p.faint \"Pale\" 2.32:1", "Heading order:\n  - no h1", "renders in Helvetica",
        "Font sizes (9): 16px x4 | 15px x2\n", "color_scheme \"dark\"",   "`.gone`: 0 matches",        "`a[[`: not a usable selector",
        "first 4800px of a 9000px page",
    }) |want| {
        if (std.mem.indexOf(u8, first, want) == null) {
            std.debug.print("missing \"{s}\" in:\n{s}\n", .{ want, first });
            return error.MissingFinding;
        }
    }
    try report.viewport(vp.object);
    const second = aw.written()[first.len..];
    try t.expect(std.mem.indexOf(u8, second, "Text below WCAG AA contrast: 1 already listed above") != null);
    try t.expect(std.mem.indexOf(u8, second, "p.faint") == null and std.mem.indexOf(u8, second, "Font sizes") == null);
}
