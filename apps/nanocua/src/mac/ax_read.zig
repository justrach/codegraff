//! One element's fields for the compact tree: a batched attribute read
//! (AXUIElementCopyMultipleAttributeValues), one attribute at a time when an
//! app rejects the batch, and the few per-element calls the format needs
//! (actions, whether a value or selection is settable). Secure fields keep no
//! secret: their value is counted and dropped here. Used from the backend's queue.
const std = @import("std");
const cf = @import("cf.zig");
const axtext = @import("../axtext.zig");
const Node = axtext.Node;
const eql = axtext.eql;

extern "c" fn NSAccessibilityRoleDescription(role: *anyopaque, subrole: ?*anyopaque) ?*anyopaque;

// Children last: a closed menu heading is read without them, since asking can
// make an app fill the menu.
pub const names = [_][]const u8{ "AXRole", "AXSubrole", "AXRoleDescription", "AXTitle", "AXDescription", "AXHelp", "AXIdentifier", "AXPlaceholderValue", "AXValue", "AXValueDescription", "AXURL", "AXEnabled", "AXFocused", "AXSelected", "AXDisclosing", "AXRowIndexRange", "AXColumnIndexRange", "AXServesAsTitleForUIElements", "AXChildren", "AXVisibleChildren" };
pub const A = enum { role, subrole, role_description, title, description, help, identifier, placeholder, value, value_description, url, enabled, focused, selected, disclosing, rows, columns, titles, children, visible_children };
pub const without_children = names.len - 2;

pub const Values = struct {
    v: [names.len]?*anyopaque = @splat(null),
    /// Owns the values (a batch's array, or each one read alone).
    batch: ?cf.CFArrayRef = null,
    singles: bool = false,

    pub fn at(x: *const Values, a: A) ?*anyopaque {
        return x.v[@backingInt(a)];
    }

    pub fn deinit(x: *Values) void {
        if (x.batch) |b| cf.CFRelease(b);
        if (x.singles) for (x.v) |v| if (v) |p| cf.CFRelease(p);
    }
};

pub fn copyNames(count: usize) !cf.CFArrayRef {
    var refs: [names.len]?*const anyopaque = undefined;
    for (names[0..count], 0..) |n, i| refs[i] = cf.str(n);
    defer for (refs[0..count]) |n| cf.CFRelease(@constCast(n.?));
    return cf.CFArrayCreate(null, &refs, @intCast(count), &cf.kCFTypeArrayCallBacks) orelse error.OutOfMemory;
}

fn missing(x: *anyopaque) bool {
    return cf.CFGetTypeID(x) == cf.AXValueGetTypeID() and cf.AXValueGetType(@ptrCast(x)) == cf.ax_error;
}

/// The batch, or each attribute alone when the app rejects the batch
/// (kAXErrorIllegalArgument). `rc` says why a read failed (0: no values).
pub fn read(el: cf.AXUIElementRef, attrs: cf.CFArrayRef, labels: []const []const u8, rc: *cf.AXError) error{Failed}!Values {
    const count = labels.len;
    var out: Values = .{};
    var arr: ?cf.CFArrayRef = null;
    rc.* = cf.AXUIElementCopyMultipleAttributeValues(el, attrs, 0, &arr);
    if (rc.* == 0) {
        const vals = arr orelse return error.Failed;
        out.batch = vals;
        for (0..@min(count, @as(usize, @intCast(cf.CFArrayGetCount(vals))))) |i| {
            const x = cf.CFArrayGetValueAtIndex(vals, @intCast(i));
            out.v[i] = if (x) |p| (if (missing(p)) null else p) else null;
        }
        return out;
    }
    if (rc.* != -25201) return error.Failed;
    out.singles = true;
    var any = false;
    // The names that were requested, not the element list. An app batch asks
    // for AXWindows where the element list has AXTitle.
    for (0..count) |i| {
        const n = axtext.retryAttribute(labels, i);
        const name = cf.str(n);
        defer cf.CFRelease(name);
        var v: ?cf.CFTypeRef = null;
        if (cf.AXUIElementCopyAttributeValue(el, name, &v) == 0) if (v) |p| {
            out.v[i] = p;
            any = true;
        };
    }
    if (!any) return error.Failed;
    return out;
}

pub fn text(a: std.mem.Allocator, v: ?*anyopaque) ![]const u8 {
    const x = v orelse return "";
    if (!cf.isString(x)) return "";
    const s: cf.CFStringRef = @ptrCast(x);
    const len: usize = @intCast(cf.CFStringGetLength(s));
    if (len == 0) return "";
    const buf = try a.alloc(u8, len * 4);
    return cf.utf8Into(buf, s);
}

fn value(a: std.mem.Allocator, v: ?*anyopaque) !?axtext.Value {
    const x = v orelse return null;
    const t = cf.CFGetTypeID(x);
    if (t == cf.CFStringGetTypeID()) return .{ .string = try text(a, x) };
    if (t == cf.CFBooleanGetTypeID()) return .{ .boolean = cf.CFBooleanGetValue(@ptrCast(x)) };
    if (t == cf.CFNumberGetTypeID()) {
        if (cf.CFNumberIsFloatType(@ptrCast(x))) {
            var d: f64 = 0;
            _ = cf.CFNumberGetValue(@ptrCast(x), cf.number_double, &d);
            return .{ .float = d };
        }
        var i: i64 = 0;
        _ = cf.CFNumberGetValue(@ptrCast(x), cf.number_sint64, &i);
        return .{ .integer = i };
    }
    return .unknown;
}

fn url(a: std.mem.Allocator, v: ?*anyopaque) ![]const u8 {
    const x = v orelse return "";
    if (cf.CFGetTypeID(x) == cf.CFURLGetTypeID()) return text(a, cf.CFURLGetString(@ptrCast(x)));
    return text(a, x);
}

fn range(v: ?*anyopaque) ?[2]u32 {
    const x = v orelse return null;
    if (cf.CFGetTypeID(x) != cf.AXValueGetTypeID() or cf.AXValueGetType(@ptrCast(x)) != cf.ax_cfrange) return null;
    var r: cf.CFRange = .{ .location = 0, .length = 0 };
    if (!cf.AXValueGetValue(@ptrCast(x), cf.ax_cfrange, &r) or r.length < 1 or r.location < 0) return null;
    return .{ @intCast(r.location), @intCast(r.location + r.length - 1) };
}

pub fn settable(el: cf.AXUIElementRef, attr: []const u8) ?bool {
    const name = cf.str(attr);
    defer cf.CFRelease(name);
    var out: u8 = 0;
    if (cf.AXUIElementIsAttributeSettable(el, name, &out) != 0) return null;
    return out != 0;
}

/// What a secure field shows, counted, never kept: the app's bullets, its
/// placeholder, or a mask as long as the value. Digits are masked too.
fn secure(v: ?*anyopaque, placeholder: []const u8, description: ?*anyopaque) axtext.Secure {
    var out: axtext.Secure = .{};
    if (description) |d| if (cf.isString(d)) {
        var buf: [64]u8 = undefined;
        out.standard_description = eql(cf.utf8Into(&buf, @ptrCast(d)), axtext.Secure.standard);
    };
    const x = v orelse return out;
    if (!cf.isString(x)) return out;
    const s: cf.CFStringRef = @ptrCast(x);
    const len = cf.CFStringGetLength(s);
    if (len <= 0) return out;
    out.count = @intCast(len);
    var bullets = true;
    for (0..@intCast(len)) |i| if (cf.CFStringGetCharacterAtIndex(s, @intCast(i)) != 0x2022) {
        bullets = false;
        break;
    };
    if (bullets) {
        out.shown = .bullets;
        return out;
    }
    if (placeholder.len > 0 and placeholder.len <= 512) {
        var buf: [2048]u8 = undefined;
        if (eql(cf.utf8Into(&buf, s), placeholder)) {
            out.shown = .placeholder;
            return out;
        }
    }
    out.shown = .mask;
    return out;
}

/// `x`'s fields as a node, without its children. `closed`: a menu heading
/// whose menu isn't open, read without its actions.
pub fn node(a: std.mem.Allocator, el: cf.AXUIElementRef, x: *const Values, web: bool, closed: bool) !Node {
    var n: Node = .{
        .role = try text(a, x.at(.role)),
        .subrole = try text(a, x.at(.subrole)),
        .role_description = try text(a, x.at(.role_description)),
        .title = try text(a, x.at(.title)),
        .description = try text(a, x.at(.description)),
        .help = try text(a, x.at(.help)),
        .identifier = try text(a, x.at(.identifier)),
        .placeholder = try text(a, x.at(.placeholder)),
        .url = try url(a, x.at(.url)),
        .enabled = cf.boolean(x.at(.enabled)),
        .focused = cf.boolean(x.at(.focused)) orelse false,
        .selected = cf.boolean(x.at(.selected)),
        .rows = range(x.at(.rows)),
        .columns = range(x.at(.columns)),
        .web = web,
    };
    if (n.role_description.len == 0 and n.role.len > 0) n.role_description = try roleDescription(a, x.at(.role), x.at(.subrole));
    if (n.isSecure()) {
        n.secure = secure(x.at(.value), n.placeholder, x.at(.value_description));
        if (n.secure.?.shown != .none) n.settable = settable(el, "AXValue");
    } else {
        n.value = try value(a, x.at(.value));
        n.value_description = try text(a, x.at(.value_description));
        if (n.value != null and !eql(n.role, "AXStaticText")) n.settable = settable(el, "AXValue");
    }
    const menu_item = eql(n.role, "AXMenuItem") or eql(n.role, "AXMenuBarItem");
    if (n.selected) |sel| {
        const binary = if (n.value) |v| (v == .boolean or (v == .integer and (v.integer == 0 or v.integer == 1))) else false;
        if (eql(n.role, "AXRow") or binary or (!sel and !menu_item)) n.selection_settable = settable(el, "AXSelected");
        // A read-only control can report a default false; a row keeps it unless known read-only.
        if (!sel and n.selection_settable != true and (!eql(n.role, "AXRow") or n.selection_settable == false)) n.selected = null;
    }
    var acts: std.ArrayList([]const u8) = .empty;
    // A closed menu bar and its headings offer nothing worth a line.
    if (!closed and !eql(n.role, "AXStaticText") and !eql(n.role, "AXMenuBar")) try actions(a, el, &n, &acts);
    if (cf.boolean(x.at(.disclosing))) |open| if (settable(el, "AXDisclosing") == true) {
        n.expanded = open;
        const word: []const u8 = if (open) "Collapse" else "Expand";
        for (acts.items) |s| {
            if (eql(s, word)) break;
        } else try acts.append(a, word);
    };
    n.secondary_actions = acts.items;
    return n;
}

fn roleDescription(a: std.mem.Allocator, role: ?*anyopaque, subrole: ?*anyopaque) ![]const u8 {
    const r = role orelse return "";
    return text(a, NSAccessibilityRoleDescription(r, subrole));
}

/// The element's actions other than a plain press, as people would name them.
fn actions(a: std.mem.Allocator, el: cf.AXUIElementRef, n: *Node, out: *std.ArrayList([]const u8)) !void {
    var arr: ?cf.CFArrayRef = null;
    if (cf.AXUIElementCopyActionNames(el, &arr) != 0) return;
    const list = arr orelse return;
    defer cf.CFRelease(list);
    const count: usize = @intCast(cf.CFArrayGetCount(list));
    var seen: std.ArrayList([]const u8) = .empty;
    for (0..count) |i| {
        const name = try text(a, cf.CFArrayGetValueAtIndex(list, @intCast(i)));
        if (eql(name, "AXPress")) n.presses = true;
        var dup = false;
        for (seen.items) |s| dup = dup or eql(s, name);
        try seen.append(a, name);
        if (dup) continue;
        if (try label(a, el, n.role, name)) |l| try out.append(a, l);
    }
}

/// An action's name in the text, or null for one it leaves out.
pub fn label(a: std.mem.Allocator, el: ?cf.AXUIElementRef, role: []const u8, name: []const u8) !?[]const u8 {
    const skip = [_][]const u8{ "", "AXPress", "AXShowMenu", "AXShowDefaultUI", "AXShowAlternateUI", "AXScrollToVisible" };
    for (skip) |s| if (eql(name, s)) return null;
    if (eql(name, "AXIncrement") or eql(name, "AXDecrement"))
        return if (eql(role, "AXSlider") or eql(role, "AXDateTimeArea") or eql(role, "AXSplitter")) null else name[2..];
    if (eql(name, "AXConfirm")) return if (eql(role, "AXTextField") or eql(role, "AXTextArea")) null else "Confirm";
    if (eql(name, "AXCancel") or eql(name, "AXPick")) return if (eql(role, "AXMenuItem")) null else name[2..];
    if (eql(name, "AXRaise") or eql(name, "AXDelete")) return name[2..];
    // Page scrolling needs the scroll bars' presence, which this read doesn't take.
    if (std.mem.startsWith(u8, name, "AXScroll") and std.mem.endsWith(u8, name, "ByPage")) return null;
    // AppKit puts a custom action's name in its identifier.
    if (std.mem.startsWith(u8, name, "Name:")) {
        const nl = std.mem.indexOfScalar(u8, name, '\n') orelse name.len;
        if (nl > 5) return name[5..nl];
    }
    if (el) |e| {
        const n = cf.str(name);
        defer cf.CFRelease(n);
        var d: ?cf.CFStringRef = null;
        if (cf.AXUIElementCopyActionDescription(e, n, &d) == 0) if (d) |desc| {
            defer cf.CFRelease(desc);
            const s = try text(a, desc);
            if (s.len > 0 and !eql(s, name)) return s;
        };
    }
    return name;
}
