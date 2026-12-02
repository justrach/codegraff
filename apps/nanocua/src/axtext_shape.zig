//! What a captured tree loses before it is numbered: blank labels, decorative
//! web images, empty unlabeled groups and lists, wrappers around one child;
//! a label that names the control after it becomes its title, and the labels
//! of one row share a line. After the rules of Percepisco's format (MIT;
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

/// Text the labels of one row can share; null keeps a label on its own line.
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

/// A row or cell: the labels in it are one record's fields.
fn holdsRecord(n: *const Node) bool {
    return eql(n.role, "AXRow") or eql(n.role, "AXCell");
}

/// A control a label ending in a colon names when it comes right after it.
fn control(n: *const Node) bool {
    for ([_][]const u8{ "AXTextField", "AXTextArea", "AXComboBox", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXSlider", "AXIncrementor", "AXDateTimeArea", "AXColorWell", "AXRadioGroup" }) |r|
        if (eql(n.role, r)) return true;
    return false;
}

/// The name `label` gives `next`, the sibling after it, when it labels it:
/// the app says so (AXServesAsTitleForUIElements), or the label ends in a
/// colon and `next` is a control. Without its colon; null when `next` has a
/// title of its own.
fn nameFor(label: *const Node, next: *const Node) ?[]const u8 {
    if (!eql(label.role, "AXStaticText") or label.children.len > 0 or marked(label) or label.selected != null) return null;
    if (!blankText(next.title)) return null;
    const v = label.value orelse return null;
    if (v != .string) return null;
    const s = std.mem.trim(u8, v.string, " \t\r\n");
    if (s.len == 0) return null;
    const colon = s[s.len - 1] == ':';
    const titled = label.title_for != 0 and label.title_for == next.identity;
    if (!titled and !(colon and control(next))) return null;
    const name = std.mem.trimEnd(u8, s[0 .. s.len - @intFromBool(colon)], " ");
    return if (name.len == 0) null else name;
}

fn endsInColon(s: []const u8) bool {
    const t = std.mem.trimEnd(u8, s, " \t\r\n");
    return t.len > 0 and t[t.len - 1] == ':';
}

/// Whether `nodes[i]` can continue a row's run of labels: not one that names the control after it.
fn continuesRun(nodes: []const Node, i: usize) bool {
    if (i >= nodes.len or joinable(&nodes[i]) == null) return false;
    return i + 1 >= nodes.len or nameFor(&nodes[i], &nodes[i + 1]) == null;
}

pub const Shaper = struct {
    a: std.mem.Allocator,

    /// `nodes` shaped, as the children of `parent` (null: the roots).
    pub fn shape(s: Shaper, nodes: []const Node, parent: ?*const Node) ![]const Node {
        return s.shapeIn(nodes, parent, if (parent) |p| holdsRecord(p) else false);
    }

    /// `in_row`: inside a row or cell, through plain groups only.
    fn shapeIn(s: Shaper, nodes: []const Node, parent: ?*const Node, in_row: bool) ![]const Node {
        var out: std.ArrayList(Node) = .empty;
        for (nodes) |raw| {
            var n = raw;
            n.children = try s.shapeIn(raw.children, &raw, holdsRecord(&raw) or (in_row and unlabeledGroup(&raw)));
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
        return s.join(out.items, in_row);
    }

    /// A label that names the control after it becomes that control's title.
    /// In a row, adjacent labels are one, keeping the first's identity, values
    /// joined by a space. Elsewhere only a label ending in a colon shares a
    /// line, with the one plain label after it ("From:" and its sender):
    /// without the text's layout, a status line and the next field's label
    /// look alike, so no other two labels join.
    fn join(s: Shaper, nodes: []Node, in_row: bool) ![]const Node {
        var out: std.ArrayList(Node) = .empty;
        var i: usize = 0;
        while (i < nodes.len) {
            var first = nodes[i];
            i += 1;
            if (i < nodes.len) if (nameFor(&first, &nodes[i])) |name| {
                var named = nodes[i];
                named.title = name;
                try out.append(s.a, named);
                i += 1;
                continue;
            };
            const lead = joinable(&first) orelse {
                try out.append(s.a, first);
                continue;
            };
            var end = i;
            if (in_row) {
                while (continuesRun(nodes, end)) end += 1;
            } else if (endsInColon(lead) and continuesRun(nodes, i) and !endsInColon(joinable(&nodes[i]).?)) end = i + 1;
            if (end == i) {
                try out.append(s.a, first);
                continue;
            }
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(s.a, try valueText(s.a, first.value.?, lead));
            while (i < end) : (i += 1) {
                const t = try valueText(s.a, nodes[i].value.?, joinable(&nodes[i]).?);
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
