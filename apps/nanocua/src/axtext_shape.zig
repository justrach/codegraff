//! What a captured tree loses before it is numbered: blank labels, decorative
//! web images, empty unlabeled groups and lists, wrappers around one child;
//! adjacent labels share a line. After the rules of Percepisco's format (MIT;
//! see THIRD_PARTY_NOTICES.md), re-implemented and simplified: the rules that
//! need extra accessibility calls (whether a blank element accepts focus) are
//! decided from the fields already read. Pure.
const std = @import("std");
const axtext = @import("axtext.zig");
const Node = axtext.Node;
const eql = axtext.eql;

fn blankText(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isWhitespace(c)) return false;
    return true;
}

fn valueBlank(n: *const Node) bool {
    const v = n.value orelse return true;
    return switch (v) {
        .string => |s| blankText(s),
        else => false,
    };
}

/// Nothing to read: no title, description, help, value, placeholder or address.
pub fn saysNothing(n: *const Node) bool {
    return blankText(n.title) and blankText(n.description) and blankText(n.help) and valueBlank(n) and
        blankText(n.value_description) and blankText(n.placeholder) and n.url.len == 0;
}

/// Something the user is on, or chose: never pruned.
fn marked(n: *const Node) bool {
    return n.focused or n.selected == true or n.selected_text.len > 0;
}

/// A group that only arranges its children.
pub fn unlabeledGroup(n: *const Node) bool {
    if (!eql(n.role, "AXGroup") or !saysNothing(n) or marked(n)) return false;
    if (n.settable == true or n.expanded == true or n.visible != null or n.secondary_actions.len > 0) return false;
    if (n.web) return n.selected == null;
    return n.subrole.len == 0 or eql(n.subrole, "AXHostingView") or eql(n.subrole, "AXApplicationGroup");
}

/// A leaf the text would show as a bare role.
pub fn omitted(n: *const Node) bool {
    if (marked(n) or n.children.len > 0) return false;
    const r = n.role;
    if (eql(r, "AXStaticText")) return saysNothing(n);
    if (eql(r, "AXImage")) return n.web and saysNothing(n) and n.secondary_actions.len == 0;
    if (eql(r, "AXGroup")) return unlabeledGroup(n);
    if (eql(r, "AXList")) return n.web and saysNothing(n) and n.secondary_actions.len == 0;
    if (eql(r, "AXUnknown") or eql(r, "AXScrollArea"))
        return saysNothing(n) and !n.presses and n.secondary_actions.len == 0;
    if (eql(r, "AXButton") or eql(r, "AXLink") or eql(r, "AXRadioButton") or eql(r, "AXMenuButton"))
        return saysNothing(n) and (!n.presses or n.enabled == false) and n.secondary_actions.len == 0 and
            n.subrole.len == 0 and n.visibleIdentifier().len == 0 and n.settable != true;
    return false;
}

/// Text adjacent labels can share; null keeps a label on its own line.
fn joinable(n: *const Node) ?[]const u8 {
    if (!eql(n.role, "AXStaticText") or n.children.len > 0 or marked(n) or n.selected != null) return null;
    const v = n.value orelse return null;
    return switch (v) {
        .string => |s| if (blankText(s)) "" else s,
        .integer => |i| if (i == 0 or i == 1) null else "",
        .float => |f| if (f == 0 or f == 1) null else "",
        else => null,
    };
}

pub const Shaper = struct {
    a: std.mem.Allocator,

    /// `nodes` shaped, as the children of `parent` (null: the roots).
    pub fn shape(s: Shaper, nodes: []const Node, parent: ?*const Node) ![]const Node {
        var out: std.ArrayList(Node) = .empty;
        for (nodes) |raw| {
            var n = raw;
            n.children = try s.shape(raw.children, &raw);
            if (omitted(&n)) continue;
            if (unlabeledGroup(&n)) {
                // One child: the wrapper goes. Several, inside another plain group: they move up.
                if (n.children.len == 1) {
                    try out.append(s.a, n.children[0]);
                    continue;
                }
                if (parent) |p| if (unlabeledGroup(p) and eql(p.identifier, n.identifier)) {
                    try out.appendSlice(s.a, n.children);
                    continue;
                };
            }
            try out.append(s.a, n);
        }
        return s.join(out.items);
    }

    /// Adjacent labels as one, keeping the first's identity, values joined by a space.
    fn join(s: Shaper, nodes: []Node) ![]const Node {
        var out: std.ArrayList(Node) = .empty;
        var i: usize = 0;
        while (i < nodes.len) {
            var first = nodes[i];
            i += 1;
            const lead = joinable(&first) orelse {
                try out.append(s.a, first);
                continue;
            };
            if (i >= nodes.len or joinable(&nodes[i]) == null) {
                try out.append(s.a, first);
                continue;
            }
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(s.a, try valueText(s.a, first.value.?, lead));
            while (i < nodes.len) : (i += 1) {
                const next = joinable(&nodes[i]) orelse break;
                const t = try valueText(s.a, nodes[i].value.?, next);
                if (t.len == 0) continue;
                if (text.items.len > 0) try text.append(s.a, ' ');
                try text.appendSlice(s.a, t);
            }
            if (text.items.len == 0) continue;
            if (eql(first.title, lead)) first.title = "";
            first.value = .{ .string = text.items };
            try out.append(s.a, first);
        }
        return out.items;
    }
};

fn valueText(a: std.mem.Allocator, v: axtext.Value, joined: []const u8) ![]const u8 {
    if (v == .string) return joined;
    var buf: [64]u8 = undefined;
    return a.dupe(u8, v.text(&buf) orelse "");
}

/// The roots of a read: the window, then the menu bar; or, while a heading's
/// menu is open, that heading alone.
pub fn roots(a: std.mem.Allocator, window: ?Node, menu_bar: ?Node) ![]const Node {
    var out: std.ArrayList(Node) = .empty;
    if (menu_bar) |bar| for (bar.children) |heading| {
        if (heading.selected == true and heading.children.len > 0) {
            try out.append(a, heading);
            return out.items;
        }
    };
    if (window) |w| try out.append(a, w);
    if (menu_bar) |bar| try out.append(a, bar);
    return out.items;
}

/// At most `max` lines, in reading order; `cut` says whether any were left out.
pub fn limit(a: std.mem.Allocator, nodes: []const Node, max: usize, used: *usize, cut: *bool) ![]const Node {
    var out: std.ArrayList(Node) = .empty;
    for (nodes) |raw| {
        if (used.* >= max) {
            cut.* = true;
            break;
        }
        used.* += 1;
        var n = raw;
        n.children = try limit(a, raw.children, max, used, cut);
        try out.append(a, n);
    }
    return out.items;
}
