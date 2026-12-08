//! The compact accessibility text, element by element: one line per element,
//! `<id>[ <role>][ (<traits>)][ <details>]`, without frames or quotes. The
//! format is compatible with Percepisco's (MIT; see THIRD_PARTY_NOTICES.md):
//! its rules are re-implemented here from its documentation and tests, not
//! copied. Pure: no accessibility calls, so tests run it on made-up trees.
//! The tree, its ids and diffs are in axtext_tree.zig; pruning in axtext_shape.zig.
const std = @import("std");

/// A value as the app reports it.
pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    /// A value with no text (a struct, a date nanocua doesn't spell).
    unknown,

    /// How it reads: numbers in decimal, booleans as on and off, no empty text.
    pub fn text(v: Value, buf: []u8) ?[]const u8 {
        return switch (v) {
            .string => |s| if (s.len == 0) null else s,
            .integer => |i| std.fmt.bufPrint(buf, "{d}", .{i}) catch null,
            .float => |f| if (@round(f) == f and @abs(f) < 1e15)
                std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(f))}) catch null
            else
                std.fmt.bufPrint(buf, "{d}", .{f}) catch null,
            .boolean => |b| if (b) "on" else "off",
            .unknown => null,
        };
    }

    fn binary(v: Value) bool {
        return switch (v) {
            .boolean => true,
            .integer => |i| i == 0 or i == 1,
            .float => |f| f == 0 or f == 1,
            else => false,
        };
    }
};

/// What a secure field shows. Never its secret: the capture keeps only the
/// app's own bullets, a mask of the same length, or the field's placeholder.
pub const Secure = struct {
    shown: enum { none, bullets, mask, placeholder } = .none,
    count: u32 = 0,
    /// The app describes its value as "contains secure text".
    standard_description: bool = false,

    pub const standard = "contains secure text";
};

/// The slice of a long collection that was read: items lo..hi (hi exclusive) of total.
pub const Visible = struct {
    lo: u32,
    hi: u32,
    total: u32,
    /// The count the text prints, if any.
    shown_total: ?u32,

    pub const prefix = 100;
    pub const visible_only = 500;

    /// Null for an empty slice or one past the end. A slice inside the first
    /// hundred items prints; past them only containers whose slice comes from
    /// their bounds print one, and only under 500 items. The total printed is
    /// the collection's own count (the children array is already read), not
    /// the hundred the reference prints for a longer collection.
    pub fn init(lo: u32, hi: u32, total: u32, role: []const u8) ?Visible {
        if (lo >= hi or hi > total) return null;
        const shows = hi <= prefix or
            (total < visible_only and (usesBounds(role) or eql(role, "AXOpaqueProviderGroup") or eql(role, "AXOutline")));
        const shown: ?u32 = if (shows) total else null;
        return .{ .lo = lo, .hi = hi, .total = total, .shown_total = shown };
    }

    fn usesBounds(role: []const u8) bool {
        for ([_][]const u8{ "AXGroup", "AXGrid", "AXScrollArea", "AXToolbar", "AXTabGroup", "AXSplitGroup", "AXLayoutArea", "AXRadioGroup" }) |r|
            if (eql(role, r)) return true;
        return false;
    }
};

/// One captured element. Children make the tree; the walk fills the rest.
pub const Node = struct {
    /// "AXButton", as the platform names it.
    role: []const u8,
    subrole: []const u8 = "",
    /// The app's own name for the role ("button", "standard window").
    role_description: []const u8 = "",
    title: []const u8 = "",
    description: []const u8 = "",
    help: []const u8 = "",
    identifier: []const u8 = "",
    placeholder: []const u8 = "",
    value: ?Value = null,
    value_description: []const u8 = "",
    url: []const u8 = "",
    secure: ?Secure = null,
    settable: ?bool = null,
    enabled: ?bool = null,
    /// Null when the element has no selection state worth naming.
    selected: ?bool = null,
    selection_settable: ?bool = null,
    expanded: ?bool = null,
    focused: bool = false,
    selected_text: []const u8 = "",
    rows: ?[2]u32 = null,
    columns: ?[2]u32 = null,
    secondary_actions: []const []const u8 = &.{},
    visible: ?Visible = null,
    /// Inside a web page (AXWebArea): pruning differs there.
    web: bool = false,
    /// Offers AXPress.
    presses: bool = false,
    /// The same element across captures has the same identity.
    identity: u64 = 0,
    /// A label's one control (AXServesAsTitleForUIElements), by identity; 0 for none.
    title_for: u64 = 0,
    children: []const Node = &.{},

    pub fn isLinkDestination(n: *const Node) bool {
        return eql(n.role, "AXLink") and n.url.len > 0;
    }

    pub fn isSecure(n: *const Node) bool {
        return eql(n.subrole, "AXSecureTextField");
    }

    /// An identifier an app chose, not one AppKit made up.
    pub fn visibleIdentifier(n: *const Node) []const u8 {
        const id = n.identifier;
        if (std.mem.startsWith(u8, id, "_") or std.mem.startsWith(u8, id, "NS")) return "";
        return id;
    }
};

/// Attribute `index` of a rejected batch. The retry reads this list, not a
/// different one of the same length: an app's AXWindows is not the element's AXTitle.
pub fn retryAttribute(requested: []const []const u8, index: usize) []const u8 {
    return requested[index];
}

/// A line after its id: role, traits and details, and the visible-slice note.
pub const Rendered = struct {
    rest: []const u8,
    visible: []const u8 = "",
};

pub const unknown_role = "unknown";

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The role as printed: the app's description, with a few fixed names.
/// "menu item", "menu bar item" and "radio group" are not printed at all.
pub fn roleName(n: *const Node) []const u8 {
    const r = n.role;
    if (eql(r, "AXMenuItem")) return "menu item";
    if (eql(r, "AXMenuBarItem")) return "menu bar item";
    if (eql(r, "AXGroup") and !eql(n.role_description, unknown_role)) return "container";
    if (eql(r, "AXLink") and n.isLinkDestination()) return "link";
    if (eql(r, "AXRow")) return "row";
    if (eql(r, "AXRadioGroup")) return "radio group";
    if (eql(r, "AXGenericElement") and n.role_description.len == 0) return "element";
    return n.role_description;
}

fn printsRole(role: []const u8) bool {
    return role.len > 0 and !eql(role, "menu bar item") and !eql(role, "menu item") and !eql(role, "radio group");
}

const Kind = enum { text, integer, float, boolean, date, unknown };

/// The value shown: a secure field's mask, a switch's number as on or off.
fn displayValue(a: std.mem.Allocator, n: *const Node) !?Value {
    if (n.isSecure()) {
        const s = n.secure orelse return null;
        return switch (s.shown) {
            .none => null,
            .placeholder => if (n.placeholder.len > 0) Value{ .string = n.placeholder } else null,
            .bullets => .{ .string = try repeat(a, "\u{2022}", s.count) },
            .mask => .{ .string = try repeat(a, "\u{F79A}", s.count) },
        };
    }
    const v = n.value orelse return null;
    if (eql(n.role, "AXCheckBox") and (eql(n.subrole, "AXSwitch") or eql(n.subrole, "AXToggle"))) switch (v) {
        .integer => |i| return .{ .boolean = i != 0 },
        .float => |f| return .{ .boolean = f != 0 },
        else => {},
    };
    return v;
}

fn repeat(a: std.mem.Allocator, s: []const u8, count: u32) ![]const u8 {
    const out = try a.alloc(u8, s.len * count);
    for (0..count) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}

fn kindOf(v: ?Value) ?Kind {
    return switch (v orelse return null) {
        .string => .text,
        .integer => .integer,
        .float => .float,
        .boolean => .boolean,
        .unknown => .unknown,
    };
}

/// Some selectable controls report their selection as their value; the
/// selection trait says it already. A focused web tab keeps both.
fn valueText(n: *const Node, v: ?Value, buf: []u8) ?[]const u8 {
    const value = v orelse return null;
    const represents = n.selected != null and n.selection_settable == true and value.binary();
    if (represents and !(n.focused and eql(n.role, "AXRadioButton") and n.subrole.len == 0 and
        eql(n.role_description, "tab") and value == .boolean)) return null;
    return value.text(buf);
}

const Field = enum { title, description, url, rows, columns, help, value, value_description, secure, placeholder, identifier, actions };
const Detail = struct { field: Field, text: []const u8 };

/// More than 100 bytes and 100 characters, or a line feed on its own (not
/// in CRLF): such text moves to the end of its line.
pub fn isLong(s: []const u8) bool {
    if (s.len > 100) {
        const chars = std.unicode.utf8CountCodepoints(s) catch s.len;
        if (chars > 100) return true;
    }
    for (s, 0..) |c, i| if (c == '\n' and (i == 0 or s[i - 1] != '\r')) return true;
    return false;
}

const Details = struct {
    near: std.ArrayList(Detail) = .empty,
    far: std.ArrayList(Detail) = .empty,
    seen: std.ArrayList([]const u8) = .empty,
    repeated_url: bool = false,

    fn saw(d: *const Details, s: []const u8) bool {
        for (d.seen.items) |x| if (eql(x, s)) return true;
        return false;
    }

    /// A field once: a repeated string is dropped, a repeated URL kept but not printed.
    fn add(d: *Details, a: std.mem.Allocator, field: Field, s: []const u8) !void {
        if (s.len == 0) return;
        if (d.saw(s)) {
            if (field != .url) return;
            d.repeated_url = true;
        } else try d.seen.append(a, s);
        try (if (isLong(s)) &d.far else &d.near).append(a, .{ .field = field, .text = s });
    }
};

/// The role, traits and details of `n`. `url` is its address as displayed
/// (axtext_tree.zig spells and budgets it), or null for none.
pub fn render(a: std.mem.Allocator, n: *const Node, url: ?[]const u8) !Rendered {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const role = roleName(n);
    if (printsRole(role)) try w.print(" {s}", .{role});

    const link_value = n.isLinkDestination();
    const shown = try displayValue(a, n);
    const kind: ?Kind = if (link_value or (n.isSecure() and shown == null)) .text else kindOf(shown);
    var traits: [4][]const u8 = undefined;
    var nt: usize = 0;
    if (n.selected) |s| {
        traits[nt] = if (s) "selected" else "selectable";
        nt += 1;
    }
    if (n.enabled == false and !eql(n.role, "AXStaticText") and !eql(n.role, "AXGroup") and !link_value) {
        traits[nt] = "disabled";
        nt += 1;
    }
    if (n.expanded) |e| {
        traits[nt] = if (e) "expanded" else "collapsed";
        nt += 1;
    }
    if (n.settable == true) {
        traits[nt] = "settable";
        nt += 1;
    }
    if (nt > 0) {
        try w.writeAll(" (");
        for (traits[0..nt], 0..) |t, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(t);
        }
        if (eql(traits[nt - 1], "settable")) if (kind) |k| if (k != .text) try w.print(", {s}", .{@tagName(k)});
        try w.writeByte(')');
    }

    var d: Details = .{};
    const display_url = url orelse "";
    try d.add(a, .title, n.title);
    try d.add(a, .description, n.description);
    if (!eql(n.role, "AXImage") and !eql(n.role, "AXLink") and n.url.len > 0) try d.add(a, .url, display_url);
    if (n.rows) |r| try d.near.append(a, .{ .field = .rows, .text = try std.fmt.allocPrint(a, "{d}-{d}", .{ r[0], r[1] }) });
    if (n.columns) |c| try d.near.append(a, .{ .field = .columns, .text = try std.fmt.allocPrint(a, "{d}-{d}", .{ c[0], c[1] }) });
    try d.add(a, .help, n.help);
    var num: [64]u8 = undefined;
    if (link_value) try d.add(a, .url, display_url) else if (valueText(n, shown, &num)) |t| try d.add(a, .value, try a.dupe(u8, t));
    if (n.isSecure()) {
        if (n.secure) |s| if (s.standard_description) try d.near.append(a, .{ .field = .secure, .text = Secure.standard });
    } else try d.add(a, .value_description, n.value_description);
    try d.add(a, .placeholder, n.placeholder);
    try d.add(a, .identifier, n.visibleIdentifier());
    if (n.secondary_actions.len > 0) {
        const joined = try std.mem.join(a, ", ", n.secondary_actions);
        if (d.seen.items.len == 0 or !d.saw(joined)) try d.near.append(a, .{ .field = .actions, .text = joined });
    }
    try d.near.appendSlice(a, d.far.items);

    // Labels name the fields only when more than one is printed.
    const count = d.near.items.len - @intFromBool(d.repeated_url);
    var sep: []const u8 = " ";
    for (d.near.items) |det| {
        const label: []const u8 = switch (det.field) {
            .title => "",
            .description => "Description: ",
            .help => "Help: ",
            .value => "Value: ",
            .value_description => "Details: ",
            .placeholder => "Placeholder: ",
            .identifier => "ID: ",
            .url => if (d.repeated_url) continue else if (link_value) "Value: " else "URL: ",
            .rows => "Rows: ",
            .columns => "Columns: ",
            // These two always say what they are.
            .secure, .actions => "",
        };
        try w.writeAll(sep);
        if (count > 1) try w.writeAll(label);
        switch (det.field) {
            .secure => try w.writeAll("Details: "),
            .actions => try w.writeAll("Secondary Actions: "),
            else => {},
        }
        try w.writeAll(det.text);
        sep = ", ";
    }
    var visible: []const u8 = "";
    if (n.visible) |v| if (v.hi - v.lo < v.total) if (v.shown_total) |t| {
        visible = try std.fmt.allocPrint(a, " (showing {d}-{d} of {d} items)", .{ v.lo, v.hi, t });
    };
    return .{ .rest = try out.toOwnedSlice(), .visible = visible };
}

/// An address as displayed: no http(s) scheme, no "www.". Other schemes stay;
/// file URLs are kept whole.
pub fn spellUrl(a: std.mem.Allocator, url: []const u8) ![]const u8 {
    const sep = std.mem.indexOfAny(u8, url, ":/?#") orelse return url;
    const has_scheme = url[sep] == ':';
    const scheme = url[0..sep];
    const keeps = has_scheme and !eql(scheme, "http") and !eql(scheme, "https");
    if (keeps and std.ascii.eqlIgnoreCase(scheme, "file")) return url;
    const body = if (has_scheme) sep + 1 else 0;
    if (!std.mem.startsWith(u8, url[body..], "//")) return if (has_scheme and !keeps) url[body..] else url;
    const host = body + 2;
    const start = if (std.mem.startsWith(u8, url[host..], "www.")) host + 4 else host;
    if (keeps) return if (start == host) url else try std.mem.concat(a, u8, &.{ url[0..host], url[start..] });
    return url[start..];
}

/// Whether an address shares the 4,000-character budget: everything but file URLs.
pub fn sharesAllowance(url: []const u8) bool {
    if (url.len > 0 and (url[0] == 'h' or url[0] == 'H')) return true;
    return !(url.len >= 5 and std.ascii.eqlIgnoreCase(url[0..5], "file:"));
}

pub const url_allowance = 4000;
