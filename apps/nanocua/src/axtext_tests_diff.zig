//! The compact tree's diffs, golden, on made-up trees: unchanged reads, a new
//! window title, removed ranges, moved branches, deep sparse changes, another
//! app (a full tree), diffing off, and what the footer says. Cases follow
//! Percepisco's diff tests (MIT; see THIRD_PARTY_NOTICES.md).
const std = @import("std");
const axtext = @import("axtext.zig");
const axtree = @import("axtext_tree.zig");
const tests = @import("axtext_tests.zig");
const Node = axtext.Node;
const Reader = tests.Reader;
const gpa = std.testing.allocator;

const lead = "Diff for Window: \"Library\".";

fn button(id: u64, title: []const u8) Node {
    return .{ .role = "AXButton", .role_description = "button", .title = title, .identity = id };
}

fn window(children: []const Node) Node {
    return .{ .role = "AXWindow", .role_description = "window", .title = "Library", .identity = 1000, .children = children };
}

fn library(children: []const Node) axtree.Capture {
    return .{ .app = "Example", .window = "Library", .roots = &.{window(children)} };
}

fn updateOf(r: *const Reader) axtree.Update {
    return r.obs.?.update;
}

fn childIds(r: *const Reader) ![]u32 {
    var ids: std.ArrayList(u32) = .empty;
    for (r.obs.?.lines) |l| if (l.parent != null and l.parent.? == 0) try ids.append(gpa, l.id);
    return ids.toOwnedSlice(gpa);
}

fn expectIds(r: *const Reader, expected: []const u32) !void {
    const ids = try childIds(r);
    defer gpa.free(ids);
    try std.testing.expectEqualSlices(u32, expected, ids);
}

test "an unchanged read says so, with the current window's name; the same focus is not repeated" {
    var r: Reader = .{};
    defer r.deinit();
    var b = button(1, "Continue");
    b.focused = true;
    _ = try r.read(library(&.{b}), .{});
    try std.testing.expectEqualStrings(
        "No change in Window: \"Library\".",
        try r.read(library(&.{b}), .{}),
    );
    var renamed = library(&.{b});
    renamed.window = "Save a copy";
    try std.testing.expectEqualStrings(
        "No change in Window: \"Save a copy\".",
        try r.read(renamed, .{}),
    );
    // The focused line changed: the diff shows it, and its id is still the focus.
    b.title = "Save";
    renamed.roots = &.{window(&.{b})};
    try std.testing.expectEqualStrings(
        "Diff for Window: \"Save a copy\".\n~\t1 button Save",
        try r.read(renamed, .{}),
    );
    // Nothing focused, nothing changed: the sentence alone.
    var q: Reader = .{};
    defer q.deinit();
    _ = try q.read(library(&.{button(1, "Lorem")}), .{});
    try std.testing.expectEqualStrings("No change in Window: \"Library\".", try q.read(library(&.{button(1, "Lorem")}), .{}));
}

test "new ids start above the highest kept one; removals follow display numbers" {
    var r: Reader = .{};
    defer r.deinit();
    var items: [8]Node = undefined;
    const titles = [_][]const u8{ "Item 1", "Item 2", "Item 3", "Item 4", "Item 5", "Item 6", "Item 7", "Item 8" };
    for (&items, titles, 0..) |*b, t, i| b.* = button(1 + i, t);
    _ = try r.read(library(&items), .{});
    var with_first: [9]Node = undefined;
    with_first[0] = button(50, "New first item");
    @memcpy(with_first[1..], &items);
    try std.testing.expectEqualStrings(lead ++ "\n+\t9 button New first item", try r.read(library(&with_first), .{}));
    try expectIds(&r, &.{ 9, 1, 2, 3, 4, 5, 6, 7, 8 });
    var renamed = items[6];
    renamed.title = "Renamed";
    renamed.focused = true;
    const kept = [_]Node{ items[0], items[2], items[4], renamed, items[7] };
    try std.testing.expectEqualStrings(lead ++ "\nRemoved element IDs: 2, 4, 6, 9\n~\t7 button Renamed\nThe focused UI element is 7 button Renamed", try r.read(library(&kept), .{}));
    try expectIds(&r, &.{ 1, 3, 5, 7, 8 });
    try std.testing.expect(r.obs.?.position(9) == null);
    _ = try r.read(library(&kept), .{});
    try std.testing.expect(updateOf(&r) == .unchanged);
}

test "sparse changes deep in the tree keep their indentation" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var before: Node = button(1, "Deep item");
    var after: Node = button(1, "Edited deep item");
    for (0..80) |depth| {
        const title = try std.fmt.allocPrint(a, "Group {d}", .{depth});
        const kb = try a.alloc(Node, 1);
        kb[0] = before;
        const ka = try a.alloc(Node, 1);
        ka[0] = after;
        before = .{ .role = "AXGroup", .role_description = "group", .title = title, .identity = 100 + depth, .children = kb };
        after = .{ .role = "AXGroup", .role_description = "group", .title = title, .identity = 100 + depth, .children = ka };
    }
    var r: Reader = .{};
    defer r.deinit();
    _ = try r.read(library(&.{ before, button(2, "Shallow item") }), .{});
    const text = try r.read(library(&.{ after, button(2, "Edited shallow item") }), .{});
    try std.testing.expectEqualStrings(lead ++ "\n~" ++ comptime tests.rep("\t", 81) ++ "81 button Edited deep item\n~\t82 button Edited shallow item", text);
}

test "a branch that moves gets new ids; the siblings in order keep theirs" {
    var r: Reader = .{};
    defer r.deinit();
    const first: Node = .{ .role = "AXGroup", .role_description = "group", .title = "First", .identity = 10, .children = &.{button(11, "A")} };
    const second = button(12, "B");
    _ = try r.read(library(&.{ first, second }), .{});
    try std.testing.expectEqualStrings(lead ++ "\nRemoved element IDs: 1-2\n+\t4 container First\n+\t\t5 button A", try r.read(library(&.{ second, first }), .{}));
    try expectIds(&r, &.{ 3, 4 });
    _ = try r.read(library(&.{ second, first }), .{});
    try std.testing.expect(updateOf(&r) == .unchanged);

    // Moving the last to the front can take back its own id.
    var q: Reader = .{};
    defer q.deinit();
    const abc = [_]Node{ button(1, "A"), button(2, "B"), button(3, "C") };
    _ = try q.read(library(&abc), .{});
    try std.testing.expectEqualStrings(lead ++ "\n+\t3 button C", try q.read(library(&.{ abc[2], abc[0], abc[1] }), .{}));
    try expectIds(&q, &.{ 3, 1, 2 });
    try std.testing.expectEqualStrings(lead ++ "\n~\t3 button First\n~\t2 button Last", try q.read(library(&.{ button(3, "First"), abc[0], button(2, "Last") }), .{}));
}

test "a replacement that takes a former id accounts for the old branch's children" {
    const a = button(1, "A");
    const b = button(2, "B");
    const old: Node = .{ .role = "AXGroup", .role_description = "group", .title = "Old", .identity = 3, .children = &.{button(4, "Child")} };
    const replacement = button(5, "Replacement");
    var moved: Reader = .{};
    defer moved.deinit();
    _ = try moved.read(library(&.{ a, b, old }), .{});
    try std.testing.expectEqualStrings(lead ++ "\n+\t3 button Replacement", try moved.read(library(&.{ replacement, a, b }), .{}));
    try std.testing.expect(moved.obs.?.position(4) == null);
    var stationary: Reader = .{};
    defer stationary.deinit();
    _ = try stationary.read(library(&.{ a, b, old }), .{});
    try std.testing.expectEqualStrings(lead ++ "\nRemoved element IDs: 4\n~\t3 button Replacement", try stationary.read(library(&.{ a, b, replacement }), .{}));
}

test "switching windows keeps the menu bar and names the new window" {
    var r: Reader = .{};
    defer r.deinit();
    const bar: Node = .{ .role = "AXMenuBar", .role_description = "menu bar", .identity = 900, .children = &.{.{ .role = "AXMenuBarItem", .title = "Edit", .identity = 901 }} };
    _ = try r.read(.{ .app = "Example", .window = "Library", .roots = &.{ window(&.{button(1, "Open")}), bar } }, .{});
    const guest: Node = .{ .role = "AXWindow", .subrole = "AXStandardWindow", .role_description = "standard window", .title = "Guest", .identity = 2000, .children = &.{button(2, "Start")} };
    try std.testing.expectEqualStrings(
        "Diff for Window: \"Guest\".\n" ++
            "Removed element IDs: 0-1\n+4 standard window Guest\n+\t5 button Start",
        try r.read(.{ .app = "Example", .window = "Guest", .roots = &.{ guest, bar } }, .{}),
    );
}

test "a new root at the same place shows only what is visibly different" {
    var r: Reader = .{};
    defer r.deinit();
    var keep = button(1, "Keep");
    keep.focused = true;
    _ = try r.read(library(&.{keep}), .{});
    const second: Node = .{ .role = "AXWindow", .role_description = "window", .title = "Second", .identity = 3000, .children = &.{keep} };
    const text = try r.read(.{ .app = "Example", .window = "Library", .roots = &.{second} }, .{});
    try std.testing.expectEqualStrings(lead ++ "\n~0 window Second", text);
    var fresh = keep;
    fresh.identity = 4;
    _ = try r.read(.{ .app = "Example", .window = "Library", .roots = &.{.{ .role = "AXWindow", .role_description = "window", .title = "Second", .identity = 3000, .children = &.{fresh} }} }, .{});
    try std.testing.expect(updateOf(&r) == .unchanged);
}

test "another app, or diff off, is the whole tree, numbered from zero" {
    var r: Reader = .{};
    defer r.deinit();
    const first = button(1, "First");
    _ = try r.read(.{ .app = "Example", .window = "Library", .roots = &.{first} }, .{});
    const both = [_]Node{ button(2, "Inserted"), first };
    try std.testing.expectEqualStrings(lead ++ "\n+1 button Inserted", try r.read(.{ .app = "Example", .window = "Library", .roots = &both }, .{}));
    try std.testing.expectEqualStrings("Window: \"Library\", App: Example.\n0 button Inserted\n1 button First\n", try r.read(.{ .app = "Example", .window = "Library", .roots = &both }, .{ .diff = false }));
    _ = try r.read(.{ .app = "Example", .window = "Library", .roots = &both }, .{});
    try std.testing.expect(updateOf(&r) == .unchanged);
    try std.testing.expectEqualStrings("Window: \"Library\", App: Other.\n0 button Inserted\n1 button First\n", try r.read(.{ .app = "Other", .window = "Library", .roots = &both }, .{}));
}

test "a repeat read sends the footer only when it changed, after a short lead-in" {
    var r: Reader = .{};
    defer r.deinit();
    const lorem: Node = .{ .role = "AXRow", .role_description = "row", .title = "Lorem", .selected = true, .identity = 1 };
    var dolor: Node = .{ .role = "AXRow", .role_description = "row", .title = "Dolor", .selected = false, .identity = 2 };
    var box: Node = .{ .role = "AXCheckBox", .role_description = "checkbox", .title = "Ipsum", .value = .{ .integer = 0 }, .identity = 3 };
    const note = "Note: Pay special attention to the content selected by the user. If the user asks a question or refers to the content they are looking at on-screen, they might be referring to the selected content (but they might be referring to something else that's visible, too).";
    const first = try r.read(library(&.{ lorem, dolor, box }), .{});
    try std.testing.expect(std.mem.endsWith(u8, first, "\n\nSelected:\n\t1 row (selected) Lorem\n\n" ++ note));
    // Ticking the box: the change alone.
    box.value = .{ .integer = 1 };
    try std.testing.expectEqualStrings("Diff for Window: \"Library\".\n~\t3 checkbox Ipsum, Value: 1", try r.read(library(&.{ lorem, dolor, box }), .{}));
    try std.testing.expectEqualStrings("No change in Window: \"Library\".", try r.read(library(&.{ lorem, dolor, box }), .{}));
    // Another row selected: the footer again, once.
    var unpicked = lorem;
    unpicked.selected = false;
    dolor.selected = true;
    try std.testing.expectEqualStrings("Diff for Window: \"Library\".\n~\t1 row (selectable) Lorem\n~\t2 row (selected) Dolor\nSelected:\n\t2 row (selected) Dolor\n\n" ++ note, try r.read(library(&.{ unpicked, dolor, box }), .{}));
    try std.testing.expectEqualStrings("No change in Window: \"Library\".", try r.read(library(&.{ unpicked, dolor, box }), .{}));
    // Nothing selected any more: said once, since silence means unchanged.
    dolor.selected = false;
    try std.testing.expectEqualStrings("Diff for Window: \"Library\".\n~\t2 row (selectable) Dolor\nNothing is focused or selected.", try r.read(library(&.{ unpicked, dolor, box }), .{}));
    // A whole tree always carries its footer.
    dolor.selected = true;
    _ = try r.read(library(&.{ unpicked, dolor, box }), .{});
    try std.testing.expect(std.mem.endsWith(u8, try r.read(library(&.{ unpicked, dolor, box }), .{ .diff = false }), "\n\nSelected:\n\t2 row (selected) Dolor\n\n" ++ note));
}

test "the footer: new focus, selected text, selected elements, and focus outside the tree" {
    var r: Reader = .{};
    defer r.deinit();
    var first = button(1, "First");
    first.focused = true;
    const second = button(2, "Second");
    _ = try r.read(library(&.{ first, second }), .{});
    first.focused = false;
    var now = second;
    now.focused = true;
    try std.testing.expectEqualStrings("No change in Window: \"Library\".\nThe focused UI element is 2 button Second", try r.read(library(&.{ first, now }), .{}));

    // A label joined with its neighbour still answers for itself in the footer.
    var joined: Reader = .{};
    defer joined.deinit();
    const original: Node = .{ .role = "AXStaticText", .role_description = "text", .value = .{ .string = "A-one" }, .focused = true, .identity = 7 };
    var shown = original;
    shown.value = .{ .string = "A-one B-two" };
    try std.testing.expectEqualStrings("Window: \"Labels\", App: Example.\n0 text A-one B-two\n\nThe focused UI element is 0 text A-one", try joined.read(.{ .app = "Example", .window = "Labels", .roots = &.{shown}, .focus = &original }, .{}));
    var picked = original;
    picked.selected_text = "one";
    try std.testing.expectEqualStrings("No change in Window: \"Labels\".\nSelected text: ```\none\n```\n\nNote: Pay special attention to the content selected by the user. If the user asks a question or refers to the content they are looking at on-screen, they might be referring to the selected content (but they might be referring to something else that's visible, too).", try joined.read(.{ .app = "Example", .window = "Labels", .roots = &.{shown}, .focus = &picked }, .{}));

    // Selected rows, unless a menu is open; a focused group nowhere in the tree gets the next id.
    var rows: Reader = .{};
    defer rows.deinit();
    const row: Node = .{ .role = "AXRow", .title = "Lorem", .selected = true, .identity = 8 };
    const text = try rows.read(.{ .app = "Example", .window = "Tabs", .roots = &.{ row, button(9, "Ipsum") } }, .{});
    try std.testing.expect(std.mem.endsWith(u8, text, "\n\nSelected:\n\t0 row (selected) Lorem\n\nNote: Pay special attention to the content selected by the user. If the user asks a question or refers to the content they are looking at on-screen, they might be referring to the selected content (but they might be referring to something else that's visible, too)."));
    const group: Node = .{ .role = "AXGroup", .role_description = "group", .focused = true, .identity = 10 };
    const menu: Node = .{ .role = "AXMenu", .role_description = "menu", .identity = 11 };
    var off: Reader = .{};
    defer off.deinit();
    try std.testing.expectEqualStrings("Window: \"Tabs\", App: Example.\n0 row (selected) Lorem\n1 menu\n\nThe focused UI element is 2 container", try off.read(.{ .app = "Example", .window = "Tabs", .roots = &.{ row, menu }, .focus = &group }, .{}));
    try std.testing.expectEqual(@as(?u32, 2), off.obs.?.focus_id);
}

test "a rejected app batch retries the app attributes, not the element list" {
    const app = [_][]const u8{ "AXTitle", "AXFocusedWindow", "AXMainWindow", "AXWindows", "AXMenuBar", "AXFocusedUIElement" };
    const element = [_][]const u8{ "AXRole", "AXSubrole", "AXRoleDescription", "AXTitle", "AXDescription", "AXHelp" };
    try std.testing.expectEqualStrings("AXWindows", axtext.retryAttribute(&app, 3));
    try std.testing.expectEqualStrings("AXTitle", axtext.retryAttribute(&app, 0));
    try std.testing.expect(!std.mem.eql(u8, axtext.retryAttribute(&app, 3), element[3]));
    try std.testing.expectEqualStrings("AXTitle", axtext.retryAttribute(&element, 3));
}

test "only the visible range changing is a diff" {
    var r: Reader = .{};
    defer r.deinit();
    var list: Node = .{ .role = "AXList", .role_description = "list", .identity = 2, .children = &.{button(3, "Row")}, .visible = .{ .lo = 0, .hi = 1, .total = 120, .shown_total = 120 } };
    _ = try r.read(library(&.{list}), .{});
    list.visible = .{ .lo = 0, .hi = 1, .total = 121, .shown_total = 121 };
    const text = try r.read(library(&.{list}), .{});
    try std.testing.expect(std.mem.indexOf(u8, text, "No change") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "showing 0-1 of 121 items") != null);
}

test "an empty refresh reports the elements that left" {
    var r: Reader = .{};
    defer r.deinit();
    _ = try r.read(library(&.{button(1, "Stay")}), .{});
    const text = try r.read(.{ .app = "Example", .window = "Library", .roots = &.{} }, .{});
    try std.testing.expect(std.mem.indexOf(u8, text, "Removed element IDs:") != null);
}
