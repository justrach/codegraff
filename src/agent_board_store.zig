//! Pure-Zig `flock`-guarded durable local store for `agent_board`.
//! Zero external deps, zero startup I/O when the feature flag is off.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const max_channel_len: usize = 64;
pub const max_subject_len: usize = 160;
pub const max_body_len: usize = 8192;
pub const max_tags: usize = 8;
pub const max_tag_len: usize = 32;
const max_log_bytes: usize = 8 * 1024 * 1024;

/// Tests redirect board storage here instead of touching the repo or HOME.
pub var test_dir: ?[]const u8 = null;

pub const Post = struct {
    seq: u64 = 0,
    thread_id: []const u8 = "",
    channel: []const u8 = "general",
    subject: []const u8 = "",
    author: []const u8 = "",
    ts_ms: i64 = 0,
    tags: []const []const u8 = &.{},
    body: []const u8 = "",
};

pub const PostRequest = struct {
    thread_id: []const u8 = "",
    channel: []const u8 = "general",
    subject: []const u8 = "",
    author: []const u8 = "",
    ts_ms: i64 = 0,
    tags: []const []const u8 = &.{},
    body: []const u8 = "",
};

pub const ThreadSummary = struct {
    thread_id: []const u8,
    channel: []const u8,
    subject: []const u8,
    post_count: usize,
    last_seq: u64,
    last_author: []const u8,
    last_ts_ms: i64,
};

pub const UnreadSummary = struct {
    count: usize = 0,
    latest_seq: u64 = 0,
    sample_thread: []const u8 = "",
};

pub fn boardDir(io: Io, arena: Allocator, cwd: []const u8, home: []const u8) ?[]const u8 {
    if (test_dir) |d| return d;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = (if (cwd.len == 0 or std.mem.eql(u8, cwd, "."))
        std.process.currentPath(io, &buf)
    else
        Io.Dir.cwd().realPathFile(io, cwd, &buf)) catch return null;
    const abs_cwd = arena.dupe(u8, buf[0..n]) catch return null;
    switch (@import("git_dirs.zig").resolve(io, arena, abs_cwd)) {
        .found => |d| return std.fmt.allocPrint(arena, "{s}/.graff/board", .{d.common_dir}) catch null,
        else => {},
    }
    if (home.len == 0) return null;
    const hash = std.hash.Wyhash.hash(0x626f6172, abs_cwd);
    return std.fmt.allocPrint(arena, "{s}/.graff/boards/{x:0>16}", .{ home, hash }) catch null;
}

fn logPath(arena: Allocator, dir_path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/posts.jsonl", .{dir_path});
}

fn lockPath(arena: Allocator, dir_path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/board.lock", .{dir_path});
}

fn validate(req: PostRequest) ![]const u8 {
    const body = std.mem.trim(u8, req.body, " \t\r\n");
    if (body.len == 0) return error.BoardEmptyBody;
    if (body.len > max_body_len) return error.BoardBodyTooLarge;
    const chan = if (req.channel.len == 0) "general" else req.channel;
    if (chan.len > max_channel_len) return error.BoardChannelTooLong;
    if (req.subject.len > max_subject_len) return error.BoardSubjectTooLong;
    if (req.tags.len > max_tags) return error.BoardTooManyTags;
    for (req.tags) |t| if (t.len == 0 or t.len > max_tag_len) return error.BoardInvalidTag;
    return chan;
}

fn readAllPosts(io: Io, arena: Allocator, dir_path: []const u8) ![]Post {
    const path = try logPath(arena, dir_path);
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_log_bytes)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    var out: std.ArrayList(Post) = .empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        const p = std.json.parseFromSliceLeaky(Post, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        if (p.seq == 0 or p.thread_id.len == 0) continue;
        try out.append(arena, p);
    }
    return out.items;
}

pub fn post(io: Io, arena: Allocator, dir_path: []const u8, req: PostRequest) !Post {
    const req_channel = try validate(req);
    try Io.Dir.cwd().createDirPath(io, dir_path);
    const lp = try lockPath(arena, dir_path);
    const lock = try Io.Dir.cwd().createFile(io, lp, .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);

    const existing = try readAllPosts(io, arena, dir_path);
    var max_seq: u64 = 0;
    var inherited_channel: ?[]const u8 = null;
    var inherited_subject: ?[]const u8 = null;
    for (existing) |p| {
        if (p.seq > max_seq) max_seq = p.seq;
        if (req.thread_id.len > 0 and std.mem.eql(u8, p.thread_id, req.thread_id)) {
            if (inherited_channel == null) inherited_channel = p.channel;
            if (inherited_subject == null and p.subject.len > 0) inherited_subject = p.subject;
        }
    }
    const seq = max_seq + 1;
    const thread_id = if (req.thread_id.len > 0) req.thread_id else try std.fmt.allocPrint(arena, "t-{d}", .{seq});
    const channel = inherited_channel orelse req_channel;
    const subject = if (req.subject.len > 0) req.subject else (inherited_subject orelse "");
    const committed: Post = .{
        .seq = seq,
        .thread_id = thread_id,
        .channel = channel,
        .subject = subject,
        .author = req.author,
        .ts_ms = req.ts_ms,
        .tags = req.tags,
        .body = std.mem.trimEnd(u8, req.body, "\r\n"),
    };

    var aw: Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    try s.write(committed);
    try aw.writer.writeByte('\n');

    const path = try logPath(arena, dir_path);
    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
    defer f.close(io);
    const end: u64 = (try f.stat(io)).size;
    try f.writePositionalAll(io, aw.writer.buffered(), end);
    return committed;
}

pub fn listThreads(io: Io, arena: Allocator, dir_path: []const u8, channel_filter: []const u8, limit: usize) ![]ThreadSummary {
    const posts = try readAllPosts(io, arena, dir_path);
    var map: std.StringHashMapUnmanaged(usize) = .empty;
    var out: std.ArrayList(ThreadSummary) = .empty;
    for (posts) |p| {
        if (channel_filter.len > 0 and !std.mem.eql(u8, p.channel, channel_filter)) continue;
        if (map.get(p.thread_id)) |idx| {
            var item = &out.items[idx];
            item.post_count += 1;
            if (p.seq >= item.last_seq) {
                item.last_seq = p.seq;
                item.last_author = p.author;
                item.last_ts_ms = p.ts_ms;
            }
            if (item.subject.len == 0 and p.subject.len > 0) item.subject = p.subject;
        } else {
            const idx = out.items.len;
            try map.put(arena, p.thread_id, idx);
            try out.append(arena, .{
                .thread_id = p.thread_id,
                .channel = p.channel,
                .subject = p.subject,
                .post_count = 1,
                .last_seq = p.seq,
                .last_author = p.author,
                .last_ts_ms = p.ts_ms,
            });
        }
    }
    @import("stable_sort.zig").sort(ThreadSummary, out.items, {}, struct {
        fn lt(_: void, a: ThreadSummary, b: ThreadSummary) bool {
            return a.last_seq > b.last_seq;
        }
    }.lt);
    const cap = if (limit == 0) 25 else limit;
    return out.items[0..@min(out.items.len, cap)];
}

pub fn readThread(io: Io, arena: Allocator, dir_path: []const u8, thread_id: []const u8, channel_filter: []const u8, since_seq: u64, limit: usize) ![]Post {
    const posts = try readAllPosts(io, arena, dir_path);
    var out: std.ArrayList(Post) = .empty;
    const cap = if (limit == 0) 50 else limit;
    for (posts) |p| {
        if (p.seq <= since_seq) continue;
        if (thread_id.len > 0 and !std.mem.eql(u8, p.thread_id, thread_id)) continue;
        if (channel_filter.len > 0 and !std.mem.eql(u8, p.channel, channel_filter)) continue;
        try out.append(arena, p);
        if (out.items.len >= cap) break;
    }
    return out.items;
}

fn containsFold(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn hasTag(tags: []const []const u8, tag: []const u8) bool {
    for (tags) |t| if (std.ascii.eqlIgnoreCase(t, tag)) return true;
    return false;
}

pub fn search(io: Io, arena: Allocator, dir_path: []const u8, query: []const u8, channel_filter: []const u8, tag_filter: []const u8, limit: usize) ![]Post {
    const posts = try readAllPosts(io, arena, dir_path);
    var out: std.ArrayList(Post) = .empty;
    const cap = if (limit == 0) 25 else limit;
    var i: usize = posts.len;
    while (i > 0) {
        i -= 1;
        const p = posts[i];
        if (channel_filter.len > 0 and !std.mem.eql(u8, p.channel, channel_filter)) continue;
        if (tag_filter.len > 0 and !hasTag(p.tags, tag_filter)) continue;
        const hit = query.len == 0 or
            containsFold(p.subject, query) or
            containsFold(p.body, query) or
            containsFold(p.author, query) or
            blk: {
                for (p.tags) |t| if (containsFold(t, query)) break :blk true;
                break :blk false;
            };
        if (!hit) continue;
        try out.append(arena, p);
        if (out.items.len >= cap) break;
    }
    return out.items;
}

fn inList(list: []const []const u8, item: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, item)) return true;
    return false;
}

pub fn unreadSince(io: Io, arena: Allocator, dir_path: []const u8, threads: []const []const u8, channels: []const []const u8, self_author: []const u8, after_seq: u64) UnreadSummary {
    const posts = readAllPosts(io, arena, dir_path) catch return .{};
    var out: UnreadSummary = .{};
    for (posts) |p| {
        if (p.seq <= after_seq) continue;
        if (self_author.len > 0 and std.mem.eql(u8, p.author, self_author)) continue;
        if (!inList(threads, p.thread_id) and !inList(channels, p.channel)) continue;
        out.count += 1;
        if (p.seq > out.latest_seq) {
            out.latest_seq = p.seq;
            out.sample_thread = p.thread_id;
        }
    }
    return out;
}

test "agent_board_store: post, reply, list, read, search, unread, and validation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = pbuf[0..try tmp.dir.realPath(io, &pbuf)];
    var a_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a_state.deinit();
    const a = a_state.allocator();

    try std.testing.expectError(error.BoardEmptyBody, post(io, a, dir, .{ .body = "   " }));
    const p1 = try post(io, a, dir, .{ .channel = "perf", .subject = "MCP cache", .author = "root", .ts_ms = 10, .tags = &.{"mcp"}, .body = "Split monolithic cache" });
    try std.testing.expectEqual(@as(u64, 1), p1.seq);
    try std.testing.expectEqualStrings("t-1", p1.thread_id);
    const p2 = try post(io, a, dir, .{ .thread_id = p1.thread_id, .author = "worker-1", .ts_ms = 20, .tags = &.{"done"}, .body = "Sharded under .codegraff/mcp-cache" });
    try std.testing.expectEqual(@as(u64, 2), p2.seq);
    try std.testing.expectEqualStrings("perf", p2.channel);
    try std.testing.expectEqualStrings("MCP cache", p2.subject);
    const p3 = try post(io, a, dir, .{ .channel = "ops", .subject = "Other", .author = "worker-2", .ts_ms = 30, .body = "unrelated note" });
    try std.testing.expectEqual(@as(u64, 3), p3.seq);

    const all = try listThreads(io, a, dir, "", 10);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqualStrings("t-3", all[0].thread_id);
    const perf_only = try listThreads(io, a, dir, "perf", 10);
    try std.testing.expectEqual(@as(usize, 1), perf_only.len);
    try std.testing.expectEqual(@as(usize, 2), perf_only[0].post_count);

    const page = try readThread(io, a, dir, "t-1", "", 1, 10);
    try std.testing.expectEqual(@as(usize, 1), page.len);
    try std.testing.expectEqual(@as(u64, 2), page[0].seq);

    const hits = try search(io, a, dir, "SHARDED", "", "done", 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqual(@as(u64, 2), hits[0].seq);

    const unread_root = unreadSince(io, a, dir, &.{"t-1"}, &.{}, "root", 0);
    try std.testing.expectEqual(@as(usize, 1), unread_root.count); // skips own p1, excludes ops p3
    try std.testing.expectEqual(@as(u64, 2), unread_root.latest_seq);
}
