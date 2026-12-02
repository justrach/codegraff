//! What the compact tree leaves out or joins before numbering, golden; and
//! how its size compares with the lines format on the same made-up window.
const std = @import("std");
const axtext = @import("axtext.zig");
const axtree = @import("axtext_tree.zig");
const shape = @import("axtext_shape.zig");
const tree = @import("tree.zig");
const tests = @import("axtext_tests.zig");
const Node = axtext.Node;
const gpa = std.testing.allocator;

fn text(id: u64, s: []const u8) Node {
    return .{ .role = "AXStaticText", .role_description = "text", .value = .{ .string = s }, .identity = id };
}

fn group(id: u64, children: []const Node) Node {
    return .{ .role = "AXGroup", .role_description = "group", .identity = id, .children = children };
}

fn shaped(roots: []const Node) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const out = try (shape.Shaper{ .a = arena.allocator() }).shape(roots, null);
    var r: tests.Reader = .{};
    defer r.deinit();
    const t = try r.read(.{ .app = "Example", .window = "Lorem", .roots = out }, .{});
    return gpa.dupe(u8, t["Window: \"Lorem\", App: Example.\n".len..]);
}

fn expectShaped(expected: []const u8, roots: []const Node) !void {
    const got = try shaped(roots);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

test "blank labels go, unless focused" {
    try expectShaped("0 text Lorem\n", &.{ text(1, "  "), text(2, ""), text(3, "Lorem") });
    var blank = text(4, " ");
    blank.focused = true;
    try expectShaped("0 text  \n\nThe focused UI element is 0 text  ", &.{blank});
}

fn row(children: []const Node) Node {
    return .{ .role = "AXRow", .role_description = "row", .identity = 20, .children = children };
}

test "the labels of one row share a line, keeping the first one's identity" {
    try expectShaped("0 row\n\t1 text Lorem ipsum dolor\n", &.{row(&.{ text(1, "Lorem"), text(2, "ipsum"), text(3, "dolor") })});
    // Through the plain group a cell often is.
    try expectShaped("0 row\n\t1 text Lorem ipsum\n", &.{row(&.{group(4, &.{ text(1, "Lorem"), text(2, "ipsum") })})});
    var focused = text(2, "ipsum");
    focused.focused = true;
    try expectShaped("0 row\n\t1 text Lorem\n\t2 text ipsum\n\t3 text dolor\n\nThe focused UI element is 2 text ipsum", &.{row(&.{ text(1, "Lorem"), focused, text(3, "dolor") })});
    // A button between them keeps them apart.
    try expectShaped("0 row\n\t1 text Lorem\n\t2 button Sit\n\t3 text dolor\n", &.{row(&.{ text(1, "Lorem"), .{ .role = "AXButton", .role_description = "button", .title = "Sit", .identity = 9 }, text(3, "dolor") })});
    // A label naming the field after it leaves the run for the field.
    const field: Node = .{ .role = "AXTextField", .role_description = "text field", .value = .{ .string = "sit" }, .identity = 5 };
    try expectShaped("0 row\n\t1 text Lorem\n\t2 text field Ipsum, Value: sit\n", &.{row(&.{ text(1, "Lorem"), text(2, "Ipsum:"), field })});
}

test "a label the app names as a control's title becomes that title" {
    var label = text(1, "Lorem");
    label.title_for = 2;
    const field: Node = .{ .role = "AXTextField", .role_description = "text field", .value = .{ .string = "ipsum" }, .identity = 2 };
    try expectShaped("0 text field Lorem, Value: ipsum\n", &.{ label, field });
    // A control with a title of its own keeps it, and the label its line.
    var titled = field;
    titled.title = "Dolor";
    try expectShaped("0 text Lorem\n1 text field Dolor, Value: ipsum\n", &.{ label, titled });
    // A label for some other element, or a colon before something that is not a control.
    var elsewhere = text(1, "Lorem");
    elsewhere.title_for = 9;
    try expectShaped("0 text Lorem\n1 text field ipsum\n", &.{ elsewhere, field });
    try expectShaped("0 text Sit:\n1 button Amet\n", &.{ text(1, "Sit:"), .{ .role = "AXButton", .role_description = "button", .title = "Amet", .identity = 3 } });
}

test "a status line and the next field's label stay apart; the label names its field" {
    const account: Node = .{ .role = "AXPopUpButton", .role_description = "pop up button", .description = "Account", .value = .{ .string = "Example" }, .identity = 3 };
    try expectShaped("0 text Last synced lorem minutes ago\n1 pop up button Account, Value: Example\n", &.{ text(1, "Last synced lorem minutes ago"), text(2, "Account:"), account });
    // Outside a row two labels share a line only as a label ending in a colon and its value.
    try expectShaped("0 text Lorem\n1 text Ipsum\n", &.{ text(1, "Lorem"), text(2, "Ipsum") });
    try expectShaped("0 text Status: Connected\n1 text Dolor\n", &.{ text(1, "Status:"), text(2, "Connected"), text(3, "Dolor") });
    try expectShaped("0 text From:\n1 text To: sit\n", &.{ text(1, "From:"), text(2, "To:"), text(3, "sit") });
}

test "wrappers around one child go; plain groups inside plain groups move up" {
    try expectShaped("0 button Lorem\n", &.{group(1, &.{group(2, &.{.{ .role = "AXButton", .role_description = "button", .title = "Lorem", .identity = 3 }})})});
    const two = [_]Node{ .{ .role = "AXButton", .role_description = "button", .title = "Lorem", .identity = 5 }, .{ .role = "AXButton", .role_description = "button", .title = "Ipsum", .identity = 6 } };
    const three = [_]Node{ .{ .role = "AXButton", .role_description = "button", .title = "Dolor", .identity = 8 }, .{ .role = "AXButton", .role_description = "button", .title = "Sit", .identity = 9 } };
    try expectShaped("0 container\n\t1 button Lorem\n\t2 button Ipsum\n\t3 button Dolor\n\t4 button Sit\n", &.{group(1, &.{ group(4, &two), group(7, &three) })});
    // A named group stays, and so does a plain one under a window.
    var named = group(4, &two);
    named.title = "Amet";
    try expectShaped("0 window\n\t1 container Amet\n\t\t2 button Lorem\n\t\t3 button Ipsum\n\t4 container\n\t\t5 button Dolor\n\t\t6 button Sit\n", &.{.{ .role = "AXWindow", .role_description = "window", .identity = 1, .children = &.{ named, group(7, &three) } }});
}

test "empty groups, unnamed blank controls and web decoration go; blank fields stay" {
    const field: Node = .{ .role = "AXTextField", .role_description = "text field", .identity = 2 };
    const image: Node = .{ .role = "AXImage", .role_description = "image", .web = true, .identity = 3 };
    const named_image: Node = .{ .role = "AXImage", .role_description = "image", .web = true, .description = "Lorem", .identity = 4 };
    const native_image: Node = .{ .role = "AXImage", .role_description = "image", .identity = 5 };
    const list: Node = .{ .role = "AXList", .role_description = "list", .web = true, .identity = 6 };
    const dead: Node = .{ .role = "AXButton", .role_description = "button", .identity = 7 };
    const live: Node = .{ .role = "AXButton", .role_description = "button", .presses = true, .identity = 8 };
    const spacer: Node = .{ .role = "AXUnknown", .role_description = "unknown", .identity = 9 };
    try expectShaped("0 text field\n1 image Lorem\n2 image\n3 button\n", &.{ group(1, &.{}), field, image, named_image, native_image, list, dead, live, spacer });
}

test "roots: the window and one menu bar, or the heading whose menu is open" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const win: Node = .{ .role = "AXWindow", .identity = 1 };
    const headings = [_]Node{ .{ .role = "AXMenuBarItem", .title = "Lorem", .identity = 3 }, .{ .role = "AXMenuBarItem", .title = "Ipsum", .identity = 4 }, .{ .role = "AXMenuBarItem", .title = "Dolor", .identity = 5 } };
    const bar: Node = .{ .role = "AXMenuBar", .identity = 2, .children = &headings };
    const closed = try shape.roots(a, win, bar);
    try std.testing.expectEqual(@as(usize, 2), closed.len);
    try std.testing.expectEqual(@as(u64, 2), closed[1].identity);
    var open = headings;
    open[1].selected = true;
    open[1].children = &.{.{ .role = "AXMenu", .identity = 6 }};
    const opened = try shape.roots(a, win, .{ .role = "AXMenuBar", .identity = 2, .children = &open });
    try std.testing.expectEqual(@as(usize, 1), opened.len);
    try std.testing.expectEqual(@as(u64, 4), opened[0].identity);
    try std.testing.expectEqual(@as(usize, 1), (try shape.roots(a, null, bar)).len);
    try std.testing.expectEqual(@as(usize, 0), (try shape.roots(a, null, null)).len);
}

test "a line budget keeps the first lines in reading order" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const roots = [_]Node{ group(1, &.{ text(2, "a"), text(3, "b") }), text(4, "c") };
    var used: usize = 0;
    var cut = false;
    const out = try shape.limit(arena.allocator(), &roots, 2, &used, &cut);
    try std.testing.expect(cut);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqual(@as(usize, 1), out[0].children.len);
}

/// Roughly how a tokenizer splits text: a token per four letters or digits
/// of a word, one per other symbol, tab or line feed; spaces join words.
/// An estimate for comparing two formats, not any model's real count.
pub fn approxTokens(s: []const u8) usize {
    var n: usize = 0;
    var run: usize = 0;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c >= 0x80) {
            if (c < 0x80 or c >= 0xc0) run += 1;
            continue;
        }
        n += (run + 3) / 4;
        run = 0;
        if (c != ' ') n += 1;
    }
    return n + (run + 3) / 4;
}

/// The lines format of the same tree, as ax.zig writes it: containers with
/// nothing to say left out, their children moved up.
fn writeLines(w: *std.Io.Writer, nodes: []const Node, opts: tree.Options, ref: *u32, depth: usize) !void {
    for (nodes) |n| {
        var buf: [64]u8 = undefined;
        const value = if (n.value) |v| v.text(&buf) orelse "" else "";
        const old: tree.Node = .{ .role = n.role, .subrole = n.subrole, .title = n.title, .description = n.description, .value = value, .enabled = n.enabled orelse true, .focused = n.focused, .selected = n.selected orelse false, .frame = .{ 120, 80 + @as(f64, @floatFromInt(ref.*)) * 24, 240, 22 } };
        var child_depth = depth;
        if (opts.includes(old)) {
            ref.* += 1;
            try opts.write(w, old, ref.*, depth);
            child_depth += 1;
        }
        try writeLines(w, n.children, opts, ref, child_depth);
    }
}

/// A made-up notes window: toolbar, a sidebar of 40 notes inside layout
/// groups, an editor, a status line; the menu bar's headings.
fn notesWindow(a: std.mem.Allocator, edited: bool) ![]const Node {
    var notes: std.ArrayList(Node) = .empty;
    for (0..40) |i| {
        const title = try std.fmt.allocPrint(a, "Lorem ipsum note {d}", .{i});
        const date = try std.fmt.allocPrint(a, "{d}/11/2026", .{1 + i % 28});
        const labels = try a.dupe(Node, &.{ text(301 + i * 4, title), text(302 + i * 4, date) });
        const cells = try a.dupe(Node, &.{group(300 + i * 4, labels)});
        try notes.append(a, .{ .role = "AXRow", .role_description = "row", .selected = i == 3, .identity = 200 + i, .children = cells });
    }
    const tool = struct {
        fn b(id: u64, d: []const u8) Node {
            return .{ .role = "AXButton", .role_description = "button", .description = d, .presses = true, .identity = id };
        }
    }.b;
    const body: []const u8 = if (edited) "Dolor sit amet, consectetur adipiscing elit. Sed do eiusmod." else "Dolor sit amet, consectetur adipiscing elit.";
    const window = try a.dupe(Node, &.{.{ .role = "AXWindow", .subrole = "AXStandardWindow", .role_description = "standard window", .title = "Notes", .identity = 1, .children = try a.dupe(Node, &.{
        .{ .role = "AXToolbar", .role_description = "toolbar", .identity = 2, .children = try a.dupe(Node, &.{ group(3, try a.dupe(Node, &.{tool(4, "New Note")})), group(5, try a.dupe(Node, &.{tool(6, "Delete")})), group(7, try a.dupe(Node, &.{tool(8, "Share")})), .{ .role = "AXTextField", .subrole = "AXSearchField", .role_description = "search text field", .placeholder = "Search", .settable = true, .identity = 9 } }) },
        group(10, try a.dupe(Node, &.{ .{ .role = "AXScrollArea", .role_description = "scroll area", .identity = 11, .children = try a.dupe(Node, &.{.{ .role = "AXOutline", .role_description = "outline", .description = "Notes", .identity = 12, .children = notes.items }}) }, .{ .role = "AXScrollArea", .role_description = "scroll area", .identity = 13, .children = try a.dupe(Node, &.{.{ .role = "AXTextArea", .role_description = "text entry area", .value = .{ .string = body }, .settable = true, .focused = true, .identity = 14 }}) } })),
        text(15, "40 notes"),
        .{ .role = "AXButton", .subrole = "AXCloseButton", .role_description = "close button", .identity = 16 },
        .{ .role = "AXButton", .subrole = "AXMinimizeButton", .role_description = "minimize button", .identity = 17 },
    }) }});
    var headings: std.ArrayList(Node) = .empty;
    for ([_][]const u8{ "Example", "File", "Edit", "Format", "View", "Window", "Help" }, 0..) |h, i| try headings.append(a, .{ .role = "AXMenuBarItem", .role_description = "menu bar item", .title = h, .identity = 50 + i });
    return try std.mem.concat(a, Node, &.{ window, &.{.{ .role = "AXMenuBar", .role_description = "menu bar", .identity = 49, .children = headings.items }} });
}

test "size: the compact format and its diffs against the lines format, same made-up window" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try notesWindow(a, false);
    const raw_edited = try notesWindow(a, true);
    const sizes = struct {
        fn lines(al: std.mem.Allocator, roots: []const Node, frames: bool) ![]const u8 {
            var out: std.Io.Writer.Allocating = .init(al);
            try out.writer.writeAll("app \"Example\" pid 1\n");
            var ref: u32 = 0;
            try writeLines(&out.writer, roots, .{ .include_frames = frames }, &ref, 0);
            return out.written();
        }
    };
    const lines = try sizes.lines(a, raw, false);
    const lines_frames = try sizes.lines(a, raw, true);
    const shaper: shape.Shaper = .{ .a = a };
    var r: tests.Reader = .{};
    defer r.deinit();
    const full = try a.dupe(u8, try r.read(.{ .app = "Example", .window = "Notes", .roots = try shaper.shape(raw, null) }, .{}));
    const same = try a.dupe(u8, try r.read(.{ .app = "Example", .window = "Notes", .roots = try shaper.shape(raw, null) }, .{}));
    const changed = try a.dupe(u8, try r.read(.{ .app = "Example", .window = "Notes", .roots = try shaper.shape(raw_edited, null) }, .{}));
    try std.testing.expect(full.len < lines.len);
    try std.testing.expect(changed.len * 5 < full.len);
    try std.testing.expect(std.mem.startsWith(u8, changed, "Diff for Window: "));
    try std.testing.expect(std.mem.indexOf(u8, changed, "~\t\t") != null);
    std.debug.print(
        \\compact-tree size (made-up notes window, bytes / approx tokens):
        \\  lines, frames:      {d} / {d}
        \\  lines, no frames:   {d} / {d}
        \\  compact, full:      {d} / {d}
        \\  compact, unchanged: {d} / {d}
        \\  compact, one edit:  {d} / {d}
        \\
    , .{ lines_frames.len, approxTokens(lines_frames), lines.len, approxTokens(lines), full.len, approxTokens(full), same.len, approxTokens(same), changed.len, approxTokens(changed) });
}

test "the token estimate counts words, symbols and layout" {
    try std.testing.expectEqual(@as(usize, 4), approxTokens("Lorem ipsum"));
    try std.testing.expectEqual(@as(usize, 4), approxTokens("\t1 a,"));
}
