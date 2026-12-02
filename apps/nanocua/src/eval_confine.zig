//! The live utility eval's confinement (evals/utility/LIVE.md): every call goes
//! to the one app the eval launched, and only tools that work inside that app
//! pass. Pure, so the rules are tested without a desktop. The driver
//! (eval_driver.zig) applies them before the production hub sees a call.
const std = @import("std");
const tools = @import("tools.zig");

pub const Decision = union(enum) {
    /// The call's arguments, rewritten to name the app under test.
    forward: std.json.Value,
    /// Not run: the reply the agent reads instead.
    refuse: []const u8,
};

pub const unavailable = "Unavailable in this eval: it reads and acts only in the app under test. Use get_ui_tree and act on its refs.";
pub const other_app = "Only the app under test is reachable in this eval: leave out pid and app.";
pub const no_whole_screen = "The whole screen is off in this eval: leave out whole_screen.";
pub const no_menus = "Menus are off limits in this eval: use the controls in the app's window.";
pub const no_window_controls = "Window controls are off limits in this eval: use the controls in the app's window.";

/// Whether a tool takes `pid` and `app` to choose where it works.
fn scoped(tool: tools.Tool) bool {
    return switch (tool) {
        .get_ui_tree, .click, .type_text, .press_key, .scroll => true,
        else => false,
    };
}

/// What happens to `tool` called with `args` when only app `pid`, named
/// `name`, may be read or touched. Allocates the rewritten arguments in `a`.
pub fn decide(a: std.mem.Allocator, tool: tools.Tool, args: ?std.json.Value, pid: i32, name: []const u8) !Decision {
    switch (tool) {
        // Other apps' names, pictures and launches; a hover can land anywhere.
        .list_apps, .screenshot, .open_app, .move_mouse => return .{ .refuse = unavailable },
        else => {},
    }
    var obj: std.json.ObjectMap = .empty;
    if (args) |v| if (v == .object) {
        var it = v.object.iterator();
        while (it.next()) |e| try obj.put(a, e.key_ptr.*, e.value_ptr.*);
    };
    if (obj.get("whole_screen")) |w| if (w != .bool or w.bool) return .{ .refuse = no_whole_screen };
    if (obj.get("pid")) |p| if (p != .integer or p.integer != pid) return .{ .refuse = other_app };
    if (obj.get("app")) |n| {
        if (n != .string or !std.ascii.eqlIgnoreCase(std.mem.trim(u8, n.string, " "), name)) return .{ .refuse = other_app };
        _ = obj.orderedRemove("app");
    }
    if (scoped(tool)) try obj.put(a, "pid", .{ .integer = pid });
    return .{ .forward = .{ .object = obj } };
}

/// Why an element may not be pressed, typed into or scrolled, by its AX role
/// and subrole; null if it may. A menu opens over the user's screen (and some
/// apps list recent documents there); a window's full-screen, zoom and
/// minimize buttons move it to another Space or out of reach.
pub fn offLimits(role: []const u8, subrole: []const u8) ?[]const u8 {
    const menu_roles = [_][]const u8{ "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem", "AXMenuButton" };
    for (menu_roles) |r| if (std.mem.eql(u8, role, r)) return no_menus;
    const chrome = [_][]const u8{ "AXFullScreenButton", "AXZoomButton", "AXMinimizeButton" };
    for (chrome) |r| if (std.mem.eql(u8, subrole, r)) return no_window_controls;
    return null;
}

const testing = std.testing;

fn decideJson(a: std.mem.Allocator, tool: tools.Tool, json: []const u8) !Decision {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    return decide(a, tool, v, 42, "Calculator");
}

fn forwarded(a: std.mem.Allocator, d: Decision) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, d.forward, .{});
}

test "every scoped call is pinned to the app under test" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"pid\":42}", try forwarded(a, try decideJson(a, .get_ui_tree, "{}")));
    try testing.expectEqualStrings("{\"pid\":42}", try forwarded(a, try decide(a, .get_ui_tree, null, 42, "Calculator")));
    try testing.expectEqualStrings("{\"format\":\"compact\",\"pid\":42}", try forwarded(a, try decideJson(a, .get_ui_tree, "{\"format\":\"compact\",\"pid\":42}")));
    try testing.expectEqualStrings("{\"keys\":\"enter\",\"pid\":42}", try forwarded(a, try decideJson(a, .press_key, "{\"keys\":\"enter\",\"app\":\" calculator \"}")));
    try testing.expectEqualStrings("{\"ref\":3,\"x\":1,\"y\":2,\"pid\":42}", try forwarded(a, try decideJson(a, .click, "{\"ref\":3,\"x\":1,\"y\":2}")));
    // set_value works through its ref alone, which only the app under test's tree hands out.
    try testing.expectEqualStrings("{\"ref\":3,\"value\":\"7*6\"}", try forwarded(a, try decideJson(a, .set_value, "{\"ref\":3,\"value\":\"7*6\"}")));
}

test "other apps, the whole screen and out-of-app tools are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]tools.Tool{ .list_apps, .screenshot, .open_app, .move_mouse }) |t|
        try testing.expectEqualStrings(unavailable, (try decideJson(a, t, "{}")).refuse);
    try testing.expectEqualStrings(other_app, (try decideJson(a, .get_ui_tree, "{\"pid\":1}")).refuse);
    try testing.expectEqualStrings(other_app, (try decideJson(a, .get_ui_tree, "{\"pid\":\"42\"}")).refuse);
    try testing.expectEqualStrings(other_app, (try decideJson(a, .click, "{\"app\":\"Mail\",\"ref\":1}")).refuse);
    try testing.expectEqualStrings(no_whole_screen, (try decideJson(a, .click, "{\"whole_screen\":true,\"x\":1,\"y\":1}")).refuse);
    try testing.expectEqualStrings(no_whole_screen, (try decideJson(a, .type_text, "{\"whole_screen\":\"yes\",\"text\":\"a\"}")).refuse);
    try testing.expectEqualStrings("{\"whole_screen\":false,\"text\":\"a\",\"pid\":42}", try forwarded(a, try decideJson(a, .type_text, "{\"whole_screen\":false,\"text\":\"a\"}")));
}

test "menus and window controls are off limits; the window's own controls are not" {
    for ([_][]const u8{ "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem", "AXMenuButton" }) |r|
        try testing.expectEqualStrings(no_menus, offLimits(r, "").?);
    for ([_][]const u8{ "AXFullScreenButton", "AXZoomButton", "AXMinimizeButton" }) |r|
        try testing.expectEqualStrings(no_window_controls, offLimits("AXButton", r).?);
    for ([_][]const u8{ "AXButton", "AXStaticText", "AXWindow", "", "AXMenuBarItems" }) |r| try testing.expect(offLimits(r, "") == null);
    try testing.expect(offLimits("AXButton", "AXCloseButton") == null);
    try testing.expect(offLimits("AXCheckBox", "AXSwitch") == null);
}
