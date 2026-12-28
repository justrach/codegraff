//! A bounded, process-local hint about owned retained workers. Not a registry of
//! authorities: resume still takes the checkpoint lock and validates ownership.
const std = @import("std");
const Io = std.Io;
const retained = @import("subagent_retained.zig");
const Agent = @import("agent.zig").Agent;
const Allocator = std.mem.Allocator;

pub fn enabled() bool {
    const value = std.c.getenv("GRAFF_WORKER_ROSTER") orelse return false;
    return std.mem.eql(u8, std.mem.span(value), "1");
}

fn digest(text: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &out, .{});
    return out;
}

const Stamp = struct {
    inode: @FieldType(Io.File.Stat, "inode"),
    mtime: i128,
    size: u64,

    fn read(io: Io, path: []const u8) ?Stamp {
        const s = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
        return .{ .inode = s.inode, .mtime = s.mtime.nanoseconds, .size = s.size };
    }
};

const Entry = struct {
    family: [32]u8,
    root: [32]u8,
    id: [32]u8,
    label: [48]u8 = undefined,
    len: usize = 0,
    stamp: Stamp,
};

const Recent = struct {
    items: [16]?Entry = @splat(null),
    next: usize = 0,

    fn add(list: *Recent, e: Entry) void {
        for (&list.items) |*slot| if (slot.*) |old| {
            if (std.mem.eql(u8, &e.id, &old.id)) slot.* = null;
        };
        list.items[list.next] = e;
        list.next = (list.next + 1) % list.items.len;
    }
};
var recent: Recent = .{};
var mutex = std.atomic.Value(bool).init(false);
fn lock() void {
    while (mutex.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn entry(state: *const retained.State, stamp: Stamp) Entry {
    var e: Entry = .{ .family = digest(state.record.family), .root = digest(state.root), .id = state.record.id[0..32].*, .stamp = stamp };
    // Labels are data, never raw markup, terminal controls, or new lines.
    for (state.record.label) |c| {
        if (e.len == e.label.len) break;
        e.label[e.len] = if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') c else ' ';
        e.len += 1;
    }
    return e;
}

/// Only successful runs with an atomic, completed checkpoint can be offered.
/// Called while the writer still owns the checkpoint's exclusive lock.
pub fn completed(io: Io, state: *const retained.State) void {
    if (!enabled() or !state.persisted or !retained.validId(state.record.id)) return;
    const stamp = Stamp.read(io, state.path) orelse return;
    const e = entry(state, stamp);
    lock();
    defer mutex.store(false, .release);
    recent.add(e);
}

fn render(list: Recent, a: Allocator, io: Io, root: []const u8, owner: []const u8) !?[]const u8 {
    const owner_sha = digest(owner);
    const root_sha = digest(root);
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var shown: usize = 0;
    for (0..list.items.len) |i| {
        const e = list.items[(list.next + list.items.len - 1 - i) % list.items.len] orelse continue;
        if (!std.mem.eql(u8, &e.family, &owner_sha) or !std.mem.eql(u8, &e.root, &root_sha)) continue;
        const path = try retained.pathFor(a, root, owner, &e.id);
        defer a.free(path);
        const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{path});
        defer a.free(lock_path);
        // A concurrent resume is busy; a replaced (including forgotten) or
        // missing checkpoint is stale. Do not open or deserialize histories.
        const file = Io.Dir.cwd().openFile(io, lock_path, .{ .lock = .shared, .lock_nonblocking = true }) catch continue;
        defer file.close(io);
        if (!std.meta.eql(e.stamp, Stamp.read(io, path) orelse continue)) continue;
        if (shown == 0) try out.writer.writeAll("[retained workers] Available in this session if relevant (task_id | label):");
        try out.writer.print("\n{s} | {s}", .{ &e.id, e.label[0..e.len] });
        shown += 1;
        if (shown == 4) break;
    }
    return if (shown == 0) null else try a.dupe(u8, out.written());
}

/// Called once at real turn entry, not after each tool or on a completion wake.
/// Insert before the unsent user item; never mutate an already sent prefix.
pub fn beforeHuman(root: *Agent) void {
    if (root.sub or !enabled() or root.text_only or @import("no_local_tools.zig").enabled or @import("unharnessed_mode.zig").enabled()) return;
    const items = root.messages.items;
    if (items.len == 0) return;
    const last = items[items.len - 1];
    if (@import("messages.zig").userPromptText(last) == null or @import("session_wake.zig").isLegacyPeerInject(last)) return;
    lock();
    const snapshot = recent;
    mutex.store(false, .release);
    if (snapshot.items[(snapshot.next + snapshot.items.len - 1) % snapshot.items.len] == null) return;
    var scratch = std.heap.ArenaAllocator.init(root.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const cwd = Io.Dir.cwd().realPathFileAlloc(root.io, root.agent_cwd orelse ".", a) catch return;
    const owner = root.worker_family orelse @import("http_headers.zig").sessionId(root.io);
    const text = (render(snapshot, a, root.io, cwd, owner) catch return) orelse return;
    const policy = @import("hard_policy_context.zig").load(root.io, a, root.agent_cwd, root.hard_policy);
    if (policy.denial(a, "tool.use", "subagent_resume") != null) return;
    const owned = root.arena.dupe(u8, text) catch return;
    const notice = @import("session_wake.zig").typedMessage(root.arena, root.provider.kind, owned) catch return;
    root.messages.insert(items.len - 1, notice) catch return;
    if (root.tracer) |t| t.note("worker_roster", "present");
}

test "worker roster is bounded, requires current unlocked owned checkpoint and never copies a transcript" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const id = "abcdef0123456789abcdef0123456789";
    const path = try retained.pathFor(a, root, "owner", id);
    defer a.free(path);
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "PRIVATE checkpoint text" });
    const lp = try std.fmt.allocPrint(a, "{s}.lock", .{path});
    defer a.free(lp);
    const locked = try Io.Dir.cwd().createFile(io, lp, .{ .lock = .exclusive });
    var state: retained.State = undefined;
    state.root = root;
    state.record = .{ .id = id, .family = "owner", .label = "Parser\nReader", .provider = "", .model = "" };
    var list: Recent = .{};
    const e = entry(&state, Stamp.read(io, path).?);
    list.add(e);
    list.add(e);
    try std.testing.expect((try render(list, a, io, root, "owner")) == null);
    locked.close(io);
    const note = (try render(list, a, io, root, "owner")).?;
    defer a.free(note);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, note, id));
    try std.testing.expect(std.mem.indexOf(u8, note, "Parser Reader") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "PRIVATE") == null);
    try std.testing.expect((try render(list, a, io, root, "other")) == null);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "forgotten" });
    try std.testing.expect((try render(list, a, io, root, "owner")) == null);
}
