//! A captured tree as numbered lines, and the text a model reads: the whole
//! tree on a first read, or what changed since the read before it. Elements
//! that stay in order under the same parent keep their ids; new ids start
//! above the highest kept one. Format compatible with Percepisco's (MIT; see
//! THIRD_PARTY_NOTICES.md), re-implemented from its documentation and tests.
//! Pure: no accessibility calls. The update itself is in axtext_diff.zig.
const std = @import("std");
const axtext = @import("axtext.zig");
const diff = @import("axtext_diff.zig");
const Node = axtext.Node;

/// One capture of one app: the window (or open menu) and the menu bar as roots.
pub const Capture = struct {
    app: []const u8,
    window: []const u8,
    roots: []const Node,
    /// The app's focused element as the platform reported it, before pruning
    /// joined or dropped it. Null: the first node marked focused.
    focus: ?*const Node = null,
};

pub const Line = struct {
    identity: u64,
    parent: ?u32,
    /// Its position in the previous observation, when it was kept.
    prev: ?u32,
    depth: u32,
    id: u32,
    rest: []const u8 = "",
    visible: []const u8 = "",
};

pub const Change = struct { added: bool, id: u32 };

pub const Update = union(enum) {
    full,
    unchanged,
    difference: struct { removed: []const [2]u32, changes: []const Change },
};

pub const Footer = union(enum) {
    none,
    focused: []const u8,
    text: []const u8,
    elements: []const []const u8,
};

pub const Observation = struct {
    arena: std.heap.ArenaAllocator,
    app: []const u8,
    window: []const u8,
    lines: []Line,
    /// Identity to position.
    identities: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Id to position, for ids that differ from their position.
    displaced: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    update: Update = .full,
    footer: Footer = .none,
    /// The focused element's id and identity, when it has one (it may not be a line).
    focus_id: ?u32 = null,
    focus_identity: ?u64 = null,
    /// The focused element is one of the lines, whose changes the diff shows.
    focus_line: bool = false,
    /// The ids the selected-elements footer lists.
    selected_ids: []const u32 = &.{},
    /// A repeat read writes the footer only when it says something new: the
    /// footer of the read before it was sent, or stood for one that was.
    footer_changed: bool = true,

    pub fn deinit(o: *Observation) void {
        o.arena.deinit();
    }

    pub fn position(o: *const Observation, id: u32) ?u32 {
        if (id < o.lines.len and o.lines[id].id == id) return id;
        return o.displaced.get(id);
    }

    /// The whole tree, whatever changed.
    pub fn writeFull(o: *const Observation, w: *std.Io.Writer) !void {
        try w.print("Window: \"{s}\", App: {s}.", .{ o.window, o.app });
        for (o.lines) |l| {
            try w.writeByte('\n');
            try w.splatByteAll('\t', l.depth);
            try w.print("{d}{s}{s}", .{ l.id, l.rest, l.visible });
        }
        try w.writeByte('\n');
        try o.writeContext(w);
    }

    /// The tree on a first read; afterwards what changed, and the footer only
    /// when it changed (the tool's description explains ~ and +).
    pub fn writeText(o: *const Observation, w: *std.Io.Writer) !void {
        switch (o.update) {
            .full => return o.writeFull(w),
            .unchanged => try w.print("No change in Window: \"{s}\".", .{o.window}),
            .difference => |d| {
                try w.print("Diff for Window: \"{s}\".", .{o.window});
                if (d.removed.len > 0) {
                    try w.writeAll("\nRemoved element IDs: ");
                    for (d.removed, 0..) |r, i| {
                        if (i > 0) try w.writeAll(", ");
                        if (r[0] == r[1]) try w.print("{d}", .{r[0]}) else try w.print("{d}-{d}", .{ r[0], r[1] });
                    }
                }
                for (d.changes) |c| {
                    try w.writeAll(if (c.added) "\n+" else "\n~");
                    const l = o.lines[o.position(c.id) orelse continue];
                    try w.splatByteAll('\t', l.depth);
                    try w.print("{d}{s}{s}", .{ l.id, l.rest, l.visible });
                }
            },
        }
        if (!o.footer_changed) return;
        // Silence means unchanged, so a footer that went away is said once.
        if (o.footer == .none) return w.writeAll("\nNothing is focused or selected.");
        try o.writeContext(w);
    }

    fn writeContext(o: *const Observation, w: *std.Io.Writer) !void {
        switch (o.footer) {
            .none => {},
            .focused => |line| try w.print("\nThe focused UI element is {s}", .{line}),
            .text => |s| try w.print("\nSelected text: ```\n{s}\n```\n\n" ++ selection_note, .{s}),
            .elements => |lines| {
                try w.writeAll("\nSelected:");
                for (lines) |line| try w.print("\n\t{s}", .{line});
                try w.writeAll("\n\n" ++ selection_note);
            },
        }
    }
};

const selection_note = "Note: Pay special attention to the content selected by the user. If the user asks a question or refers to the " ++
    "content they are looking at on-screen, they might be referring to the selected content (but they might be " ++
    "referring to something else that's visible, too).";

pub const Options = struct {
    /// Compare with the previous observation. Off: number from zero, print it all.
    diff: bool = true,
};

const Visit = struct { node: *const Node, parent: ?u32, prior: ?u32 };

const Builder = struct {
    a: std.mem.Allocator,
    capture: Capture,
    previous: ?*const Observation,
    lines: std.ArrayList(Line) = .empty,
    nodes: std.ArrayList(*const Node) = .empty,
    pending: std.ArrayList(Visit) = .empty,
    additions: std.ArrayList(u32) = .empty,
    largest: i64 = -1,
    keyboard: ?u32 = null,
    selected: std.ArrayList(u32) = .empty,
    has_menu: bool = false,

    fn visitChildren(b: *Builder, children: []const Node, parent: ?u32, prev_parent: ?u32) !void {
        const start = b.pending.items.len;
        var ordered = true;
        var next: u32 = std.math.maxInt(u32);
        var i = children.len;
        while (i > 0) {
            i -= 1;
            const child = &children[i];
            var prior: ?u32 = null;
            if (b.previous) |p| if (parent == null or prev_parent != null) if (p.identities.get(child.identity)) |pos| {
                if (p.lines[pos].parent == prev_parent) {
                    prior = pos;
                    if (pos > next) ordered = false;
                    next = pos;
                }
            };
            try b.pending.append(b.a, .{ .node = child, .parent = parent, .prior = prior });
        }
        if (ordered) return;
        // A moved branch loses its ids; the siblings that stayed in order keep theirs.
        var current: std.ArrayList(u32) = .empty;
        var k = b.pending.items.len;
        while (k > start) {
            k -= 1;
            if (b.pending.items[k].prior) |p| try current.append(b.a, p);
        }
        var moved = try diff.movedSiblings(b.a, current.items);
        for (b.pending.items[start..]) |*v| if (v.prior) |p| if (moved.contains(p)) {
            v.prior = null;
        };
        moved.deinit(b.a);
    }

    fn indexLines(b: *Builder) !void {
        try b.visitChildren(b.capture.roots, null, null);
        while (b.pending.pop()) |v| {
            const pos: u32 = @intCast(b.lines.items.len);
            var id = pos;
            if (b.previous) |p| {
                if (v.prior) |prior| {
                    id = p.lines[prior].id;
                    b.largest = @max(b.largest, id);
                } else try b.additions.append(b.a, pos);
            }
            const depth: u32 = if (v.parent) |par| b.lines.items[par].depth + 1 else 0;
            try b.lines.append(b.a, .{ .identity = v.node.identity, .parent = v.parent, .prev = v.prior, .depth = depth, .id = id });
            try b.nodes.append(b.a, v.node);
            if (b.keyboard == null and v.node.focused) b.keyboard = pos;
            if (v.node.selected == true) try b.selected.append(b.a, pos);
            if (axtext.eql(v.node.role, "AXMenu")) b.has_menu = true;
            try b.visitChildren(v.node.children, pos, v.prior);
        }
        for (b.additions.items, 0..) |pos, offset| b.lines.items[pos].id = @intCast(b.largest + 1 + @as(i64, @intCast(offset)));
    }

    /// Addresses share one budget, links first, then other URL fields, in reading order.
    fn urls(b: *Builder) ![]?[]const u8 {
        const out = try b.a.alloc(?[]const u8, b.nodes.items.len);
        var remaining: usize = axtext.url_allowance;
        for ([_]bool{ true, false }) |links| for (b.nodes.items, 0..) |n, i| {
            if (n.isLinkDestination() != links) continue;
            out[i] = null;
            if (n.url.len == 0 or axtext.eql(n.role, "AXImage")) continue;
            out[i] = try fit(b.a, n.url, &remaining);
        };
        return out;
    }

    fn render(b: *Builder, n: *const Node, id: u32, url: ?[]const u8) ![]const u8 {
        const r = try axtext.render(b.a, n, url);
        return std.fmt.allocPrint(b.a, "{d}{s}", .{ id, r.rest });
    }
};

fn fit(a: std.mem.Allocator, url: []const u8, remaining: *usize) ![]const u8 {
    const spelled = try axtext.spellUrl(a, url);
    if (!axtext.sharesAllowance(url)) return spelled;
    const len = std.unicode.utf8CountCodepoints(spelled) catch spelled.len;
    if (len <= remaining.*) {
        remaining.* -= len;
        return spelled;
    }
    remaining.* -|= 1;
    return "…";
}

/// Numbers `capture`'s elements and works out what changed since `previous`
/// (same app only). Strings are copied: the capture may be freed after.
pub fn build(gpa: std.mem.Allocator, capture: Capture, previous: ?*const Observation, opts: Options) !Observation {
    var obs: Observation = .{ .arena = .init(gpa), .app = "", .window = "", .lines = &.{} };
    errdefer obs.deinit();
    const a = obs.arena.allocator();
    const prev = if (opts.diff and previous != null and axtext.eql(previous.?.app, capture.app)) previous else null;
    var b: Builder = .{ .a = a, .capture = capture, .previous = prev };
    try b.indexLines();
    const lines = b.lines.items;
    obs.app = try a.dupe(u8, capture.app);
    obs.window = try a.dupe(u8, capture.window);
    obs.lines = lines;
    const same_order = b.additions.items.len == 0 and prev != null and prev.?.lines.len == lines.len;
    if (same_order) {
        obs.identities = try prev.?.identities.clone(a);
        obs.displaced = try prev.?.displaced.clone(a);
    } else for (lines, 0..) |l, i| {
        const pos: u32 = @intCast(i);
        if (l.id != pos) try obs.displaced.put(a, l.id, pos);
        try obs.identities.put(a, l.identity, pos);
    }

    const urls = try b.urls();
    for (lines, b.nodes.items, urls) |*l, n, url| {
        const r = try axtext.render(a, n, url);
        l.rest = r.rest;
        l.visible = r.visible;
    }
    try footers(&b, &obs);
    if (prev) |p| {
        obs.update = try diff.update(a, lines, b.additions.items, same_order, p);
        obs.footer_changed = !sameFooter(p, &obs);
    }
    return obs;
}

/// Whether `now`'s footer tells nothing `before`'s didn't. A focused line or a
/// selected element keeps its id; changes to its own text are in the diff.
fn sameFooter(before: *const Observation, now: *const Observation) bool {
    return switch (now.footer) {
        .none => before.footer == .none,
        .text => |s| before.footer == .text and axtext.eql(before.footer.text, s),
        .elements => before.footer == .elements and std.mem.eql(u32, before.selected_ids, now.selected_ids),
        .focused => |s| before.footer == .focused and before.focus_id == now.focus_id and
            ((before.focus_line and now.focus_line) or axtext.eql(before.footer.focused, s)),
    };
}

/// What the text ends with: selected text, else selected elements, else the focused element.
fn footers(b: *Builder, obs: *Observation) !void {
    const lines = b.lines.items;
    const next_id: u32 = @intCast(@max(b.largest + @as(i64, @intCast(b.additions.items.len)) + 1, @as(i64, @intCast(lines.len))));
    var focus_node: ?*const Node = null;
    if (b.capture.focus) |f| {
        focus_node = f;
        obs.focus_identity = f.identity;
        if (obs.identities.get(f.identity)) |pos| {
            obs.focus_id = lines[pos].id;
            obs.focus_line = true;
            // A group shows what its line shows; anything else its own fields.
            obs.footer = .{ .focused = if (axtext.eql(f.role, "AXGroup"))
                try std.fmt.allocPrint(b.a, "{d}{s}", .{ lines[pos].id, lines[pos].rest })
            else
                try b.render(f, lines[pos].id, try spelledUrl(b.a, f)) };
        } else {
            obs.focus_id = next_id;
            obs.footer = .{ .focused = try b.render(f, next_id, try spelledUrl(b.a, f)) };
        }
    } else if (b.keyboard) |pos| {
        focus_node = b.nodes.items[pos];
        obs.focus_id = lines[pos].id;
        obs.focus_identity = lines[pos].identity;
        obs.focus_line = true;
        obs.footer = .{ .focused = try std.fmt.allocPrint(b.a, "{d}{s}", .{ lines[pos].id, lines[pos].rest }) };
    }
    // A secure field's selection is never shown.
    if (focus_node) |f| if (f.selected_text.len > 0 and !f.isSecure()) {
        obs.footer = .{ .text = try b.a.dupe(u8, f.selected_text) };
        return;
    };
    if (b.has_menu or b.selected.items.len == 0) return;
    const texts = try b.a.alloc([]const u8, b.selected.items.len);
    const ids = try b.a.alloc(u32, b.selected.items.len);
    for (b.selected.items, texts, ids) |pos, *t, *id| {
        t.* = try std.fmt.allocPrint(b.a, "{d}{s}", .{ lines[pos].id, lines[pos].rest });
        id.* = lines[pos].id;
    }
    obs.footer = .{ .elements = texts };
    obs.selected_ids = ids;
}

fn spelledUrl(a: std.mem.Allocator, n: *const Node) !?[]const u8 {
    if (n.url.len == 0 or axtext.eql(n.role, "AXImage")) return null;
    return try axtext.spellUrl(a, n.url);
}
