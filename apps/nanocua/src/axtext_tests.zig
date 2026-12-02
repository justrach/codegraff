//! The compact tree's text, golden: three examples from Percepisco's own tests
//! (MIT; see THIRD_PARTY_NOTICES.md) re-typed as fixtures, then each element
//! rule on made-up trees. A whole tree matches the reference byte for byte; a
//! repeat read opens with a shorter line and repeats no unchanged footer, where
//! the reference explains ~ and + and repeats the footer every time (ADR 0384).
const std = @import("std");
const axtext = @import("axtext.zig");
const axtree = @import("axtext_tree.zig");
const Node = axtext.Node;
const gpa = std.testing.allocator;

/// Successive reads of one app, each compared with the one before.
pub const Reader = struct {
    obs: ?axtree.Observation = null,
    out: std.Io.Writer.Allocating = .init(gpa),

    pub fn read(r: *Reader, capture: axtree.Capture, opts: axtree.Options) ![]const u8 {
        const next = try axtree.build(gpa, capture, if (r.obs) |*o| o else null, opts);
        if (r.obs) |*o| o.deinit();
        r.obs = next;
        r.out.clearRetainingCapacity();
        try r.obs.?.writeText(&r.out.writer);
        return r.out.written();
    }

    pub fn deinit(r: *Reader) void {
        if (r.obs) |*o| o.deinit();
        r.out.deinit();
    }
};

/// `s`, `n` times.
pub fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        @setEvalBranchQuota(10 * n + 1000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

fn button(id: u64, title: []const u8) Node {
    return .{ .role = "AXButton", .role_description = "button", .title = title, .identity = id };
}

// The library window of Percepisco's reference capture (AppTreeTests).
const collection: Node = .{ .role = "AXList", .role_description = "collection", .identity = 3, .secondary_actions = &.{ "AXScrollToTop", "AXScrollToBottom" }, .children = &.{button(4, "macOS Tahoe 26")} };
const add: Node = .{ .role = "AXButton", .role_description = "button", .description = "Add", .help = "New virtual machine", .identifier = "plus", .identity = 6, .secondary_actions = &.{ "Increment", "Decrement", "Delete", "Cancel", "Remove from toolbar" } };
const scroll: Node = .{ .role = "AXScrollArea", .role_description = "scroll area", .identity = 2, .children = &.{collection} };
const scroll_with_menu: Node = .{ .role = "AXScrollArea", .role_description = "scroll area", .identity = 2, .children = &.{ collection, menu } };
const toolbar: Node = .{ .role = "AXToolbar", .role_description = "toolbar", .identity = 5, .children = &.{add} };
const close: Node = .{ .role = "AXButton", .subrole = "AXCloseButton", .role_description = "close button", .identity = 7 };
const zoom: Node = .{ .role = "AXButton", .subrole = "AXFullScreenButton", .role_description = "full screen button", .help = "this button also has an action to zoom the window", .secondary_actions = &.{"zoom the window"}, .identity = 8 };
const minimize: Node = .{ .role = "AXButton", .subrole = "AXMinimizeButton", .role_description = "minimize button", .identity = 9 };
const caption: Node = .{ .role = "AXStaticText", .role_description = "text", .value = .{ .string = "VirtualBuddy" }, .identity = 10 };
fn heading(id: u64, title: []const u8) Node {
    return .{ .role = "AXMenuBarItem", .role_description = "menu bar item", .title = title, .identity = id };
}
const menu_bar: Node = .{ .role = "AXMenuBar", .role_description = "menu bar", .identity = 11, .children = &.{ heading(12, "VirtualBuddy"), heading(13, "Edit"), heading(14, "View"), heading(15, "Guest"), heading(16, "Window"), heading(17, "Help") } };
fn library(children: []const Node) Node {
    return .{ .role = "AXWindow", .subrole = "AXStandardWindow", .role_description = "standard window", .title = "VirtualBuddy", .identifier = "library", .focused = true, .secondary_actions = &.{"Raise"}, .identity = 1, .children = children };
}
fn item(id: u64, title: []const u8, help: []const u8, identifier: []const u8) Node {
    return .{ .role = "AXMenuItem", .role_description = "menu item", .title = title, .help = help, .identifier = identifier, .identity = id };
}
const menu: Node = .{ .role = "AXMenu", .role_description = "menu", .secondary_actions = &.{"Cancel"}, .identity = 20, .children = &.{
    item(21, "Show in Finder", "", "folder"),
    item(22, "Configure…", "", "menuAction:"),
    item(23, "Duplicate", "Duplicate this virtual machine.", "menuAction:"),
    item(24, "Rename", "", "menuAction:"),
    item(25, "Move to Trash", "", "menuAction:"),
} };

test "Percepisco example 1: the reference library window, in full" {
    var r: Reader = .{};
    defer r.deinit();
    const text = try r.read(.{ .app = "VirtualBuddy", .window = "VirtualBuddy", .roots = &.{ library(&.{ scroll, toolbar, close, zoom, minimize, caption }), menu_bar } }, .{});
    try std.testing.expectEqualStrings("Window: \"VirtualBuddy\", App: VirtualBuddy.\n" ++
        "0 standard window VirtualBuddy, ID: library, Secondary Actions: Raise\n" ++
        "\t1 scroll area\n" ++
        "\t\t2 collection Secondary Actions: AXScrollToTop, AXScrollToBottom\n" ++
        "\t\t\t3 button macOS Tahoe 26\n" ++
        "\t4 toolbar\n" ++
        "\t\t5 button Description: Add, Help: New virtual machine, ID: plus, Secondary Actions: Increment, Decrement, Delete, Cancel, Remove from toolbar\n" ++
        "\t6 close button\n" ++
        "\t7 full screen button Help: this button also has an action to zoom the window, Secondary Actions: zoom the window\n" ++
        "\t8 minimize button\n" ++
        "\t9 text VirtualBuddy\n" ++
        "10 menu bar\n" ++
        "\t11 VirtualBuddy\n" ++
        "\t12 Edit\n" ++
        "\t13 View\n" ++
        "\t14 Guest\n" ++
        "\t15 Window\n" ++
        "\t16 Help\n" ++
        "\n" ++
        "The focused UI element is 0 standard window VirtualBuddy, ID: library, Secondary Actions: Raise", text);
}

test "Percepisco example 2: opening a context menu, as a diff" {
    var r: Reader = .{};
    defer r.deinit();
    _ = try r.read(.{ .app = "VirtualBuddy", .window = "VirtualBuddy", .roots = &.{ library(&.{ scroll, toolbar, close, zoom, minimize, caption }), menu_bar } }, .{});
    const again: Node = .{ .role = "AXStaticText", .role_description = "text", .value = .{ .string = "VirtualBuddy" }, .identity = 30 };
    const sharing: Node = .{ .role = "AXMenuButton", .role_description = "menu button", .title = "Window sharing", .identity = 31 };
    const text = try r.read(.{ .app = "VirtualBuddy", .window = "VirtualBuddy", .roots = &.{ library(&.{ scroll_with_menu, toolbar, again, sharing }), menu_bar } }, .{});
    // The focus is where it was, so no footer.
    try std.testing.expectEqualStrings("Diff for Window: \"VirtualBuddy\".\n" ++
        "Removed element IDs: 6-9\n" ++
        "+\t\t17 menu Secondary Actions: Cancel\n" ++
        "+\t\t\t18 Show in Finder, ID: folder\n" ++
        "+\t\t\t19 Configure…, ID: menuAction:\n" ++
        "+\t\t\t20 Duplicate, Help: Duplicate this virtual machine., ID: menuAction:\n" ++
        "+\t\t\t21 Rename, ID: menuAction:\n" ++
        "+\t\t\t22 Move to Trash, ID: menuAction:\n" ++
        "+\t23 text VirtualBuddy\n" ++
        "+\t24 menu button Window sharing", text);
}

fn libraryWindow(children: []const Node) Node {
    return .{ .role = "AXWindow", .role_description = "window", .title = "Library", .identity = 100, .children = children };
}

test "Percepisco example 3: removed ranges, and changes in display order" {
    var r: Reader = .{};
    defer r.deinit();
    var items: [6]Node = undefined;
    const titles = [_][]const u8{ "Item 1", "Item 2", "Item 3", "Item 4", "Item 5", "Item 6" };
    for (&items, titles, 0..) |*b, t, i| b.* = button(101 + i, t);
    _ = try r.read(.{ .app = "Example", .window = "Library", .roots = &.{libraryWindow(&items)} }, .{});
    var renamed = items[3];
    renamed.title = "Renamed";
    renamed.focused = true;
    const text = try r.read(.{ .app = "Example", .window = "Library", .roots = &.{libraryWindow(&.{ items[1], renamed, button(200, "New") })} }, .{});
    try std.testing.expectEqualStrings("Diff for Window: \"Library\".\n" ++
        "Removed element IDs: 1, 3, 6\n" ++
        "~\t4 button Renamed\n" ++
        "~\t5 button New\n" ++
        "The focused UI element is 4 button Renamed", text);
}

fn line(n: Node) ![]const u8 {
    var r: Reader = .{};
    defer r.deinit();
    const text = try r.read(.{ .app = "Example", .window = "Lorem", .roots = &.{n} }, .{});
    // One root: the header, its line, a line feed, then any footer.
    const start = std.mem.indexOfScalar(u8, text, '\n').? + 1;
    const end = std.mem.indexOfPos(u8, text, start, "\n\n") orelse text.len - 1;
    return gpa.dupe(u8, text[start..end]);
}

fn expectLine(expected: []const u8, n: Node) !void {
    const got = try line(n);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

test "roles: fixed names, unprinted menu roles, the app's description otherwise" {
    try expectLine("0 Lorem", .{ .role = "AXMenuItem", .role_description = "menu item", .title = "Lorem" });
    try expectLine("0 Ipsum", .{ .role = "AXMenuBarItem", .role_description = "menu bar item", .title = "Ipsum" });
    try expectLine("0 Dolor", .{ .role = "AXRadioGroup", .role_description = "radio group", .title = "Dolor" });
    try expectLine("0 container", .{ .role = "AXGroup", .role_description = "group" });
    try expectLine("0 unknown", .{ .role = "AXGroup", .role_description = "unknown" });
    try expectLine("0 row", .{ .role = "AXRow", .role_description = "outline row" });
    try expectLine("0 link Sit, Value: example.test/amet", .{ .role = "AXLink", .role_description = "web link", .title = "Sit", .url = "https://www.example.test/amet" });
    try expectLine("0 web link Sit", .{ .role = "AXLink", .role_description = "web link", .title = "Sit" });
    try expectLine("0 element", .{ .role = "AXGenericElement" });
    try expectLine("0 curseur Value: 0.5, Details: 50 %", .{ .role = "AXSlider", .role_description = "curseur", .value = .{ .float = 0.5 }, .value_description = "50 %" });
}

test "traits in order: selection, disabled, disclosure, settable with its kind" {
    try expectLine("0 row (selected, expanded) Lorem", .{ .role = "AXRow", .title = "Lorem", .selected = true, .expanded = true });
    try expectLine("0 cell (selectable, disabled, collapsed, settable, integer) 3", .{ .role = "AXCell", .role_description = "cell", .selected = false, .enabled = false, .expanded = false, .settable = true, .value = .{ .integer = 3 } });
    try expectLine("0 text field (settable) ipsum", .{ .role = "AXTextField", .role_description = "text field", .settable = true, .value = .{ .string = "ipsum" } });
    // Labels and groups are never called disabled, nor are links to somewhere.
    try expectLine("0 text Lorem", .{ .role = "AXStaticText", .role_description = "text", .value = .{ .string = "Lorem" }, .enabled = false });
    try expectLine("0 link example.test", .{ .role = "AXLink", .url = "http://example.test", .enabled = false });
}

test "details: fixed order, labels only when more than one prints, repeats dropped" {
    try expectLine("0 button Lorem", .{ .role = "AXButton", .role_description = "button", .title = "Lorem", .description = "Lorem" });
    try expectLine("0 button Ipsum", .{ .role = "AXButton", .role_description = "button", .description = "Ipsum" });
    try expectLine("0 cell Lorem, Rows: 1-2, Columns: 0-0, Help: Dolor, Value: Sit, Details: Amet, Placeholder: Consectetur, ID: adipiscing", .{
        .role = "AXCell",
        .role_description = "cell",
        .title = "Lorem",
        .rows = .{ 1, 2 },
        .columns = .{ 0, 0 },
        .help = "Dolor",
        .value = .{ .string = "Sit" },
        .value_description = "Amet",
        .placeholder = "Consectetur",
        .identifier = "adipiscing",
    });
    try expectLine("0 web area Lorem, URL: example.test/page", .{ .role = "AXWebArea", .role_description = "web area", .title = "Lorem", .url = "https://example.test/page" });
    // AppKit's own identifiers say nothing.
    try expectLine("0 button Lorem", .{ .role = "AXButton", .role_description = "button", .title = "Lorem", .identifier = "_NS:12" });
    try expectLine("0 switch Lorem, Value: off", .{ .role = "AXCheckBox", .subrole = "AXSwitch", .role_description = "switch", .title = "Lorem", .value = .{ .integer = 0 } });
    try expectLine("0 toggle button Description: Ipsum, Help: Dolor, Value: on, ID: sit", .{ .role = "AXButton", .subrole = "AXToggle", .role_description = "toggle button", .description = "Ipsum", .help = "Dolor", .identifier = "sit", .value = .{ .boolean = true } });
    // A selection the value repeats is said once, as a trait.
    try expectLine("0 radio button (selected) Lorem", .{ .role = "AXRadioButton", .role_description = "radio button", .title = "Lorem", .selected = true, .selection_settable = true, .value = .{ .integer = 1 } });
}

test "long or multi-line text moves to the end of its line" {
    const long = "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore.";
    try std.testing.expect(long.len > 100);
    try expectLine("0 text area Help: Sit, ID: body, Value: " ++ long, .{ .role = "AXTextArea", .role_description = "text area", .value = .{ .string = long }, .help = "Sit", .identifier = "body" });
    try expectLine("0 text area ID: notes, Value: Lorem\nipsum", .{ .role = "AXTextArea", .role_description = "text area", .value = .{ .string = "Lorem\nipsum" }, .identifier = "notes" });
    // CRLF stays in place; 101 bytes of fewer than 101 characters is short.
    try expectLine("0 text area Value: Lorem\r\nipsum, ID: notes", .{ .role = "AXTextArea", .role_description = "text area", .value = .{ .string = "Lorem\r\nipsum" }, .identifier = "notes" });
    const accented = comptime rep("é", 51);
    try std.testing.expect(!axtext.isLong(accented));
}

test "secure fields show a mask, never their text or selection" {
    var r: Reader = .{};
    defer r.deinit();
    const field: Node = .{ .role = "AXTextField", .subrole = "AXSecureTextField", .role_description = "secure text field", .identifier = "fixture-field", .secure = .{ .shown = .mask, .count = 3, .standard_description = true }, .settable = true, .focused = true, .selected_text = "lorem secret" };
    const text = try r.read(.{ .app = "Example", .window = "Sign In", .roots = &.{field} }, .{});
    try std.testing.expectEqualStrings("Window: \"Sign In\", App: Example.\n" ++
        "0 secure text field (settable) Value: \u{F79A}\u{F79A}\u{F79A}, Details: contains secure text, ID: fixture-field\n\n" ++
        "The focused UI element is 0 secure text field (settable) Value: \u{F79A}\u{F79A}\u{F79A}, Details: contains secure text, ID: fixture-field", text);
    try std.testing.expect(std.mem.indexOf(u8, text, "secret") == null);
    try expectLine("0 secure text field \u{2022}\u{2022}", .{ .role = "AXTextField", .subrole = "AXSecureTextField", .role_description = "secure text field", .secure = .{ .shown = .bullets, .count = 2 } });
    try expectLine("0 secure text field Password", .{ .role = "AXTextField", .subrole = "AXSecureTextField", .role_description = "secure text field", .placeholder = "Password", .secure = .{ .shown = .placeholder, .count = 8 } });
}

test "collections: the slice read, against the first hundred items" {
    try expectLine("0 outline Description: list view, ID: ListView (showing 20-36 of 100 items)", .{ .role = "AXOutline", .role_description = "outline", .description = "list view", .identifier = "ListView", .visible = axtext.Visible.init(20, 36, 100, "AXOutline") });
    // The reference prints "of 100 items" here; the true count is printed instead.
    try expectLine("0 table Jobs (showing 47-52 of 1000 items)", .{ .role = "AXTable", .role_description = "table", .title = "Jobs", .visible = axtext.Visible.init(47, 52, 1000, "AXTable") });
    try expectLine("0 table Jobs", .{ .role = "AXTable", .role_description = "table", .title = "Jobs", .visible = axtext.Visible.init(98, 103, 1000, "AXTable") });
    try expectLine("0 grid (showing 95-116 of 128 items)", .{ .role = "AXGrid", .role_description = "grid", .visible = axtext.Visible.init(95, 116, 128, "AXGrid") });
    try expectLine("0 tab group (showing 103-129 of 129 items)", .{ .role = "AXOpaqueProviderGroup", .role_description = "tab group", .visible = axtext.Visible.init(103, 129, 129, "AXOpaqueProviderGroup") });
    try std.testing.expect(axtext.Visible.init(0, 101, 100, "AXList") == null);
    for ([_]u32{ 499, 500, 501 }) |total| {
        const l = try line(.{ .role = "AXGroup", .role_description = "group", .title = "Items", .visible = axtext.Visible.init(249, 254, total, "AXGroup") });
        defer gpa.free(l);
        try std.testing.expectEqual(total == 499, std.mem.indexOf(u8, l, "(showing") != null);
    }
}

test "a long collection's slice states its true total, never the hundred it is measured against" {
    // A 200-row table at its top, 22 rows on screen.
    try expectLine("0 table Messages (showing 0-22 of 200 items)", .{ .role = "AXTable", .role_description = "table", .title = "Messages", .visible = axtext.Visible.init(0, 22, 200, "AXTable") });
    try expectLine("0 list (showing 0-100 of 101 items)", .{ .role = "AXList", .role_description = "list", .visible = axtext.Visible.init(0, 100, 101, "AXList") });
}

test "addresses: no http scheme or www, other schemes kept, one shared budget" {
    const a = gpa;
    try std.testing.expectEqualStrings("example.test/a?b#c", try axtext.spellUrl(a, "https://www.example.test/a?b#c"));
    try std.testing.expectEqualStrings("file:///tmp/lorem.txt", try axtext.spellUrl(a, "file:///tmp/lorem.txt"));
    try std.testing.expectEqualStrings("mailto:lorem@example.test", try axtext.spellUrl(a, "mailto:lorem@example.test"));
    const ftp = try axtext.spellUrl(a, "ftp://www.example.test/x");
    defer a.free(ftp);
    try std.testing.expectEqualStrings("ftp://example.test/x", ftp);
    try std.testing.expectEqualStrings("lorem", try axtext.spellUrl(a, "lorem"));
    // Past 4,000 characters of addresses, a link shows an ellipsis.
    const path = "https://example.test/" ++ comptime rep("a", 1980);
    var links: [3]Node = undefined;
    for (&links, 0..) |*l, i| l.* = .{ .role = "AXLink", .title = "Lorem", .url = path, .identity = i + 1 };
    var r: Reader = .{};
    defer r.deinit();
    const text = try r.read(.{ .app = "Example", .window = "Lorem", .roots = &links }, .{});
    try std.testing.expect(std.mem.endsWith(u8, text, "\n2 link Lorem, Value: …\n"));
}
