//! get_ui_tree's compact format on macOS: the app's focused window (else its
//! main, else its last) and its menu bar, or the menu-bar heading whose menu is
//! open; read element by element (ax_read.zig), pruned (axtext_shape.zig),
//! numbered and compared with this agent's previous read of the same app
//! (axtext_tree.zig). The ids printed are the refs click, type_text, scroll and
//! set_value take, valid until the next get_ui_tree. Used from the backend's queue.
const std = @import("std");
const cf = @import("cf.zig");
const ax = @import("ax.zig");
const rd = @import("ax_read.zig");
const axtext = @import("../axtext.zig");
const axtree = @import("../axtext_tree.zig");
const shape = @import("../axtext_shape.zig");
const Node = axtext.Node;

extern "c" fn usleep(us: c_uint) c_int;

const Known = struct { el: cf.AXUIElementRef, identity: u64 };

/// One agent's last compact read, kept for the next one's diff.
pub const State = struct {
    gpa: std.mem.Allocator,
    obs: ?axtree.Observation = null,
    pid: i32 = 0,
    /// The elements behind the last read's identities, retained.
    known: std.ArrayList(Known) = .empty,
    next_identity: u64 = 1,

    /// The next read is a full tree, numbered from zero.
    pub fn reset(s: *State) void {
        if (s.obs) |*o| o.deinit();
        s.obs = null;
        for (s.known.items) |k| cf.CFRelease(k.el);
        s.known.clearRetainingCapacity();
    }

    pub fn deinit(s: *State) void {
        s.reset();
        s.known.deinit(s.gpa);
    }
};

pub const Options = struct {
    max_nodes: usize = 400,
    diff: bool = true,
};

/// Elements read at most, before pruning: a page of thousands stops here.
const read_cap = 5000;

const Walk = struct {
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    state: *State,
    full: cf.CFArrayRef,
    closed: cf.CFArrayRef,
    /// Previous elements by hash (CFEqual elements hash alike): the first
    /// index, then `next` chains those that share a hash.
    by_hash: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    next: std.ArrayList(?u32) = .empty,
    /// This read's elements, retained, and where each identity is.
    seen: std.ArrayList(Known) = .empty,
    used: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    count: usize = 0,
    capped: bool = false,
    /// Labels that name one element (AXServesAsTitleForUIElements), retained
    /// until their parent's children are read and the element has an identity.
    titles: std.ArrayList(Title) = .empty,

    const Title = struct { label: u64, target: cf.AXUIElementRef };

    /// This read's identity for `el`, if the walk met it.
    fn identityOf(w: *const Walk, el: cf.AXUIElementRef) ?u64 {
        var i = w.seen.items.len;
        while (i > 0) {
            i -= 1;
            if (cf.CFEqual(w.seen.items[i].el, el)) return w.seen.items[i].identity;
        }
        return null;
    }

    fn identity(w: *Walk, el: cf.AXUIElementRef) !u64 {
        var id: ?u64 = null;
        const known = w.state.known.items;
        var at = w.by_hash.get(cf.CFHash(el));
        while (at) |i| : (at = w.next.items[i]) if (cf.CFEqual(known[i].el, el)) {
            id = known[i].identity;
            break;
        };
        // An element met twice in one read is two lines.
        if (id == null or w.used.contains(id.?)) {
            id = w.state.next_identity;
            w.state.next_identity += 1;
        }
        try w.used.put(w.gpa, id.?, @intCast(w.seen.items.len));
        try w.seen.append(w.gpa, .{ .el = @ptrCast(cf.CFRetain(el)), .identity = id.? });
        return id.?;
    }

    /// `el` and what is under it. `closed`: a menu heading read without its menu.
    fn visit(w: *Walk, el: cf.AXUIElementRef, web: bool, closed: bool, level: usize, rc: *cf.AXError) !?Node {
        if (w.count >= read_cap) {
            w.capped = true;
            return null;
        }
        const labels = if (closed) rd.names[0..rd.without_children] else rd.names[0..];
        var x = rd.read(el, if (closed) w.closed else w.full, labels, rc) catch return null;
        defer x.deinit();
        w.count += 1;
        var n = try rd.node(w.a, el, &x, web, closed);
        n.identity = try w.identity(el);
        if (axtext.eql(n.role, "AXStaticText")) if (cf.array(x.at(.titles))) |targets| if (cf.CFArrayGetCount(targets) == 1) {
            if (cf.CFArrayGetValueAtIndex(targets, 0)) |t| {
                try w.titles.ensureUnusedCapacity(w.gpa, 1);
                w.titles.appendAssumeCapacity(.{ .label = n.identity, .target = @ptrCast(cf.CFRetain(t)) });
            }
        };
        if (level > 64) return n;
        // A heading whose menu is open is read again, with its menu.
        var again: ?rd.Values = null;
        defer if (again) |*g| g.deinit();
        if (closed) {
            if (n.selected != true or !axtext.eql(n.role, "AXMenuBarItem")) return n;
            var r: cf.AXError = 0;
            again = rd.read(el, w.full, &rd.names, &r) catch return n;
        }
        const src = if (again) |*g| g else &x;
        const kids = cf.array(src.at(.children)) orelse return n;
        const total: usize = @intCast(cf.CFArrayGetCount(kids));
        const child_web = web or axtext.eql(n.role, "AXWebArea");
        var list = kids;
        var lo: usize = 0;
        var hi: usize = total;
        if (total > axtext.Visible.prefix) {
            // A long collection: what shows, else its first hundred items.
            hi = axtext.Visible.prefix;
            if (cf.array(src.at(.visible_children))) |vis| {
                const vn: usize = @intCast(cf.CFArrayGetCount(vis));
                if (vn > 0 and vn < total) {
                    list = vis;
                    lo = total;
                    hi = 0;
                    for (0..vn) |i| {
                        const k = cf.CFArrayGetValueAtIndex(vis, @intCast(i)) orelse continue;
                        const at = cf.CFArrayGetFirstIndexOfValue(kids, .{ .location = 0, .length = @intCast(total) }, k);
                        if (at < 0) continue;
                        lo = @min(lo, @as(usize, @intCast(at)));
                        hi = @max(hi, @as(usize, @intCast(at)) + 1);
                    }
                    if (lo >= hi) {
                        lo = 0;
                        hi = vn;
                    }
                }
            }
            n.visible = axtext.Visible.init(@intCast(lo), @intCast(hi), @intCast(total), n.role);
        }
        const take: usize = if (list == kids) hi - lo else @intCast(cf.CFArrayGetCount(list));
        const first: usize = if (list == kids) lo else 0;
        var children: std.ArrayList(Node) = .empty;
        // A menu bar's headings are read closed.
        const menu_bar = axtext.eql(n.role, "AXMenuBar");
        const mark = w.titles.items.len;
        for (first..first + take) |i| {
            if (w.capped) break;
            const k = cf.CFArrayGetValueAtIndex(list, @intCast(i)) orelse continue;
            var child_rc: cf.AXError = 0;
            if (try w.visit(@ptrCast(k), child_web, menu_bar, level + 1, &child_rc)) |c| try children.append(w.a, c);
        }
        // The children's labels: the element each names, read by now if it is a later sibling's.
        for (w.titles.items[mark..]) |t| {
            for (children.items) |*c| if (c.identity == t.label) {
                c.title_for = w.identityOf(t.target) orelse 0;
                break;
            };
            cf.CFRelease(t.target);
        }
        w.titles.shrinkRetainingCapacity(mark);
        n.children = children.items;
        return n;
    }

    fn deinit(w: *Walk) void {
        for (w.titles.items) |t| cf.CFRelease(t.target);
        w.titles.deinit(w.gpa);
        for (w.seen.items) |k| cf.CFRelease(k.el);
        w.seen.deinit(w.gpa);
        w.used.deinit(w.gpa);
        w.by_hash.deinit(w.gpa);
        w.next.deinit(w.gpa);
    }
};

/// An attribute as text, copied into `a`.
fn copied(a: std.mem.Allocator, el: cf.AXUIElementRef, attr: []const u8) ![]const u8 {
    const v = ax.copy(el, attr) orelse return "";
    defer cf.CFRelease(v);
    return rd.text(a, v);
}

fn find(nodes: []const Node, identity: u64) ?*const Node {
    for (nodes) |*n| {
        if (n.identity == identity) return n;
        if (find(n.children, identity)) |f| return f;
    }
    return null;
}

const app_names = [_][]const u8{ "AXTitle", "AXFocusedWindow", "AXMainWindow", "AXWindows", "AXMenuBar", "AXFocusedUIElement" };

/// Writes app `pid`'s compact tree, or what changed since this agent's last
/// compact read of it, and replaces the refs with this read's ids.
pub fn write(state: *State, refs: *ax.Refs, w: *std.Io.Writer, pid: i32, opts: Options) !ax.TreeOutcome {
    const gpa = state.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const app = cf.AXUIElementCreateApplication(pid);
    defer cf.CFRelease(app);
    _ = ax.set(app, "AXManualAccessibility", cf.kCFBooleanTrue);

    var app_refs: [app_names.len]?*const anyopaque = undefined;
    for (app_names, 0..) |n, i| app_refs[i] = cf.str(n);
    defer for (app_refs) |n| cf.CFRelease(@constCast(n.?));
    const app_attrs = cf.CFArrayCreate(null, &app_refs, app_names.len, &cf.kCFTypeArrayCallBacks) orelse return error.OutOfMemory;
    defer cf.CFRelease(app_attrs);
    var rc: cf.AXError = 0;
    var top: rd.Values = undefined;
    var tries: usize = 0;
    // Chromium builds its tree once asked (AXManualAccessibility): an empty first read is worth another.
    while (true) : (tries += 1) {
        top = rd.read(app, app_attrs, &app_names, &rc) catch {
            if (ax.shouldRetryRoot(rc) and tries < 3) {
                _ = usleep(300_000);
                continue;
            }
            return if (rc != 0) .{ .root_failed = rc } else .root_null;
        };
        if (top.v[1] != null or top.v[2] != null or top.v[3] != null or top.v[4] != null or tries >= 3) break;
        top.deinit();
        _ = usleep(300_000);
    }
    defer top.deinit();

    var walk: Walk = .{ .a = a, .gpa = gpa, .state = state, .full = try rd.copyNames(rd.names.len), .closed = try rd.copyNames(rd.without_children) };
    defer walk.deinit();
    defer cf.CFRelease(walk.full);
    defer cf.CFRelease(walk.closed);
    for (state.known.items, 0..) |k, i| {
        const gop = try walk.by_hash.getOrPut(gpa, cf.CFHash(k.el));
        try walk.next.append(gpa, if (gop.found_existing) gop.value_ptr.* else null);
        gop.value_ptr.* = @intCast(i);
    }

    const window_el: ?cf.AXUIElementRef = if (top.v[1]) |f| @ptrCast(f) else if (top.v[2]) |m| @ptrCast(m) else blk: {
        const list = cf.array(top.v[3]) orelse break :blk null;
        const n = cf.CFArrayGetCount(list);
        break :blk if (n > 0) @ptrCast(cf.CFArrayGetValueAtIndex(list, n - 1)) else null;
    };
    var window: ?Node = null;
    var window_title: []const u8 = "";
    if (window_el) |win| {
        window_title = try copied(a, win, "AXTitle");
        var r: cf.AXError = 0;
        window = try walk.visit(win, false, false, 0, &r);
    }
    var bar: ?Node = null;
    if (top.v[4]) |b| {
        var r: cf.AXError = 0;
        bar = try walk.visit(@ptrCast(b), false, false, 0, &r);
    }
    const roots = try shape.roots(a, window, bar);

    var focus: ?Node = null;
    if (top.v[5]) |f| {
        const fel: cf.AXUIElementRef = @ptrCast(f);
        var fid: ?u64 = null;
        for (walk.seen.items) |k| if (cf.CFEqual(k.el, fel)) {
            fid = k.identity;
        };
        if (fid) |id| {
            if (find(roots, id)) |n| focus = n.*;
        } else {
            var r: cf.AXError = 0;
            focus = try walk.visit(fel, false, true, 0, &r);
        }
        if (focus) |*n| if (!n.isSecure()) {
            n.selected_text = try copied(a, fel, "AXSelectedText");
        };
    }

    const shaped = try (shape.Shaper{ .a = a }).shape(roots, null);
    var used: usize = 0;
    var cut = false;
    const limited = try shape.limit(a, shaped, opts.max_nodes, &used, &cut);
    const capture: axtree.Capture = .{
        .app = try rd.text(a, top.v[0]),
        .window = window_title,
        .roots = limited,
        .focus = if (focus) |*f| f else null,
    };
    const previous: ?*const axtree.Observation = if (state.obs != null and state.pid == pid) &state.obs.? else null;
    var obs = try axtree.build(gpa, capture, previous, .{ .diff = opts.diff });
    var handed = false;
    errdefer if (!handed) obs.deinit();
    // Reserve before publishing. A failed append after `state.obs = obs`
    // would free the observation the session still points at.
    try state.known.ensureUnusedCapacity(gpa, walk.seen.items.len);

    // An empty capture still reports removals against the previous tree.
    // The static line is only the first read, when there is nothing to diff.
    // Write before replacing refs, so a failed write keeps the previous map.
    if (roots.len == 0 and previous == null) try w.writeAll("(no elements: the app shows no windows, or it doesn't support accessibility)\n") else {
        try obs.writeText(w);
        try w.writeByte('\n');
    }
    if (cut or walk.capped) try w.print("(stopped at {d} elements: ask for a larger max_nodes, up to 2000)\n", .{used});

    refs.clear();
    for (obs.lines) |l| if (walk.used.get(l.identity)) |i| try refs.put(l.id, walk.seen.items[i].el);
    if (obs.focus_id) |id| if (obs.focus_identity) |fi| if (walk.used.get(fi)) |i| try refs.put(id, walk.seen.items[i].el);

    // This read is the next one's baseline.
    if (state.obs) |*o| o.deinit();
    state.obs = obs;
    handed = true;
    state.pid = pid;
    for (state.known.items) |k| cf.CFRelease(k.el);
    state.known.clearRetainingCapacity();
    state.known.appendSliceAssumeCapacity(walk.seen.items);
    walk.seen.clearRetainingCapacity();
    return .ok;
}
