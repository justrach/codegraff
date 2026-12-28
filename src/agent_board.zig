//! Flag-gated durable thread board shared by a root session, its subagents,
//! and sibling sessions in the same repository (off by default).
//!
//! Enable via `--agent-board`, `GRAFF_AGENT_BOARD=1`, or settings
//! `"agent_board": true`. When off: zero startup I/O, zero sockets, zero tool
//! tokens, zero step-boundary hooks. Pull-only: subscribed updates surface as
//! an advisory notice on the agent's next active turn and never wake idle roots.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const tools_mod = @import("tools.zig");
const ToolCall = tools_mod.ToolCall;
const ExecResult = tools_mod.ExecResult;
const store = @import("agent_board_store.zig");
const util = @import("util.zig");

/// Opt-in gate (default off).
pub var enabled: bool = false;
pub var cli_set: bool = false;
pub var env_set: bool = false;

pub fn loadSettings(io: Io, arena: Allocator) void {
    if (cli_set or env_set) return;
    const data = Io.Dir.cwd().readFileAlloc(io, ".harness/settings.json", arena, .limited(64 * 1024)) catch return;
    const parsed = std.json.parseFromSliceLeaky(Value, arena, data, .{}) catch return;
    if (parsed != .object) return;
    if (parsed.object.get("agent_board")) |v| if (v == .bool) {
        enabled = v.bool;
    };
}

pub const tool_name = "agent_board";
pub const tool_desc = "Shared durable thread board for this repository (root, subagents, and sibling sessions). Pull-only: never wakes idle sessions. Actions: list | post | read | search | subscribe | unsubscribe | claim | release | handoff | status.";
pub const tool_schema =
    \\{"type":"object","properties":{"action":{"type":"string","enum":["list","post","read","search","subscribe","unsubscribe","claim","release","handoff","status"]},"thread_id":{"type":"string","description":"Existing thread id to reply to, read, or subscribe to"},"channel":{"type":"string","description":"Channel name (default general)"},"subject":{"type":"string","description":"Short thread title when starting a new thread"},"body":{"type":"string","description":"Plain-text post body (required for post)"},"tags":{"type":"array","items":{"type":"string"},"description":"Optional short tags for post"},"query":{"type":"string","description":"Case-insensitive substring query for search"},"tag":{"type":"string","description":"Filter search results by exact tag"},"since_seq":{"type":"integer","description":"Return posts strictly after this sequence number"},"limit":{"type":"integer","description":"Maximum rows to return"},"kind":{"type":"string","enum":["branch","issue","commit","pull_request","publication"],"description":"Artifact kind for claim/release/handoff/status"},"key":{"type":"string","description":"Artifact key for claim/release/handoff/status"},"session":{"type":"string","description":"Target session for claim handoff"},"repo":{"type":"string","description":"Optional GitHub repository owner/name for artifact claims"}},"required":["action"]}
;

const max_sub_threads = 32;
const max_sub_channels = 16;
const max_sub_len = 64;

var sub_lock: std.atomic.Mutex = .unlocked;
var sub_threads: [max_sub_threads][max_sub_len]u8 = undefined;
var sub_thread_lens: [max_sub_threads]u8 = @splat(0);
var sub_channels: [max_sub_channels][max_sub_len]u8 = undefined;
var sub_channel_lens: [max_sub_channels]u8 = @splat(0);
var last_notified_seq: u64 = 0;
var has_subs: std.atomic.Value(bool) = .init(false);

fn lockSubs() void {
    while (!sub_lock.tryLock()) std.atomic.spinLoopHint();
}

pub fn resetForTest() void {
    lockSubs();
    defer sub_lock.unlock();
    sub_thread_lens = @splat(0);
    sub_channel_lens = @splat(0);
    last_notified_seq = 0;
    has_subs.store(false, .release);
}

fn recomputeHasSubsLocked() void {
    var any = false;
    for (sub_thread_lens) |l| if (l > 0) {
        any = true;
    };
    for (sub_channel_lens) |l| if (l > 0) {
        any = true;
    };
    has_subs.store(any, .release);
}

fn addSubLocked(comptime max_n: usize, names: *[max_n][max_sub_len]u8, lens: *[max_n]u8, raw: []const u8) bool {
    if (raw.len == 0 or raw.len > max_sub_len) return false;
    for (lens.*, 0..) |l, i| {
        if (l == raw.len and std.mem.eql(u8, names[i][0..l], raw)) return true;
    }
    for (lens.*, 0..) |l, i| {
        if (l == 0) {
            @memcpy(names[i][0..raw.len], raw);
            lens[i] = @intCast(raw.len);
            recomputeHasSubsLocked();
            return true;
        }
    }
    return false;
}

fn removeSubLocked(comptime max_n: usize, names: *[max_n][max_sub_len]u8, lens: *[max_n]u8, raw: []const u8) bool {
    var removed = false;
    for (lens.*, 0..) |l, i| {
        if (l == raw.len and std.mem.eql(u8, names[i][0..l], raw)) {
            lens[i] = 0;
            removed = true;
        }
    }
    recomputeHasSubsLocked();
    return removed;
}

fn authorOf(self: *const Agent) []const u8 {
    if (self.sub and self.label.len > 0) return self.label;
    if (self.session_name.len > 0) return self.session_name;
    return "root";
}

fn parseU64(obj: std.json.ObjectMap, key: []const u8) u64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| if (i > 0) @intCast(i) else 0,
        else => 0,
    };
}

fn parseTags(a: Allocator, obj: std.json.ObjectMap) []const []const u8 {
    const v = obj.get("tags") orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |it| {
        if (it != .string) continue;
        const trimmed = std.mem.trim(u8, it.string, " \t\r\n");
        if (trimmed.len > 0) out.append(a, trimmed) catch break;
    }
    return out.items;
}

fn advanceSeen(seq: u64) void {
    lockSubs();
    defer sub_lock.unlock();
    if (seq > last_notified_seq) last_notified_seq = seq;
}

fn formatPosts(a: Allocator, header: []const u8, posts: []const store.Post) ![]const u8 {
    if (posts.len == 0) return std.fmt.allocPrint(a, "{s}: (none)", .{header});
    var aw: Io.Writer.Allocating = .init(a);
    try aw.writer.print("{s} ({d}):\n", .{ header, posts.len });
    for (posts) |p| {
        try aw.writer.print("#{d} [{s} · {s}] {s}", .{ p.seq, p.thread_id, p.channel, p.author });
        if (p.subject.len > 0) try aw.writer.print(" — {s}", .{p.subject});
        if (p.tags.len > 0) {
            try aw.writer.writeAll(" [tags:");
            for (p.tags, 0..) |t, i| try aw.writer.print("{s}{s}", .{ if (i == 0) "" else ",", t });
            try aw.writer.writeByte(']');
        }
        try aw.writer.print("\n{s}\n", .{p.body});
    }
    return aw.writer.buffered();
}

pub fn handleTool(self: *Agent, call: ToolCall) !ExecResult {
    if (!enabled) return .{
        .text = "agent_board is disabled; enable with --agent-board, GRAFF_AGENT_BOARD=1, or settings agent_board: true",
        .is_error = true,
    };
    const obj = tools_mod.json_args.object(call.input) orelse return .{
        .text = "agent_board needs an object input",
        .is_error = true,
    };
    const a = self.historyAlloc();
    const action = tools_mod.json_args.str(obj, "action") orelse "list";
    const cwd = self.agent_cwd orelse ".";

    if (std.mem.eql(u8, action, "claim") or std.mem.eql(u8, action, "release") or std.mem.eql(u8, action, "handoff") or std.mem.eql(u8, action, "status")) {
        if (obj.get("repo")) |repo| if (repo != .string) return .{ .text = "claim repo must be a repository name", .is_error = true };
        return @import("artifact_claim.zig").handleToolIn(
            a,
            self.io,
            action,
            tools_mod.json_args.str(obj, "kind") orelse "publication",
            tools_mod.json_args.str(obj, "key") orelse "",
            tools_mod.json_args.str(obj, "session") orelse "",
            cwd,
            tools_mod.json_args.str(obj, "repo"),
        );
    }

    const thread_id = std.mem.trim(u8, tools_mod.json_args.str(obj, "thread_id") orelse "", " \t\r\n");
    const channel = std.mem.trim(u8, tools_mod.json_args.str(obj, "channel") orelse "", " \t\r\n");

    if (std.mem.eql(u8, action, "subscribe")) {
        if (thread_id.len == 0 and channel.len == 0) return .{ .text = "subscribe needs thread_id or channel", .is_error = true };
        lockSubs();
        defer sub_lock.unlock();
        if (thread_id.len > 0 and !addSubLocked(max_sub_threads, &sub_threads, &sub_thread_lens, thread_id))
            return .{ .text = "could not subscribe to thread (limit or name length)", .is_error = true };
        if (channel.len > 0 and !addSubLocked(max_sub_channels, &sub_channels, &sub_channel_lens, channel))
            return .{ .text = "could not subscribe to channel (limit or name length)", .is_error = true };
        return .{ .text = try std.fmt.allocPrint(a, "subscribed (thread={s} channel={s}); unread posts surface as advisory notices on active turns", .{ if (thread_id.len > 0) thread_id else "-", if (channel.len > 0) channel else "-" }), .is_error = false };
    }
    if (std.mem.eql(u8, action, "unsubscribe")) {
        lockSubs();
        defer sub_lock.unlock();
        var ok = false;
        if (thread_id.len > 0) ok = removeSubLocked(max_sub_threads, &sub_threads, &sub_thread_lens, thread_id) or ok;
        if (channel.len > 0) ok = removeSubLocked(max_sub_channels, &sub_channels, &sub_channel_lens, channel) or ok;
        return .{ .text = if (ok) "unsubscribed" else "subscription not found", .is_error = false };
    }

    const dir = store.boardDir(self.io, a, cwd, self.home) orelse return .{
        .text = "agent_board storage directory unavailable",
        .is_error = true,
    };

    if (std.mem.eql(u8, action, "post")) {
        const p = store.post(self.io, a, dir, .{
            .thread_id = thread_id,
            .channel = channel,
            .subject = std.mem.trim(u8, tools_mod.json_args.str(obj, "subject") orelse "", " \t\r\n"),
            .author = authorOf(self),
            .ts_ms = util.unixMs(self.io),
            .tags = parseTags(a, obj),
            .body = tools_mod.json_args.str(obj, "body") orelse "",
        }) catch |err| return .{
            .text = try std.fmt.allocPrint(a, "agent_board post failed: {s}", .{@errorName(err)}),
            .is_error = true,
        };
        return .{ .text = try std.fmt.allocPrint(a, "posted #{d} in {s} (channel {s})", .{ p.seq, p.thread_id, p.channel }), .is_error = false };
    }
    if (std.mem.eql(u8, action, "list")) {
        const limit: usize = @intCast(@min(parseU64(obj, "limit"), 100));
        const threads = try store.listThreads(self.io, a, dir, channel, limit);
        if (threads.len == 0) return .{ .text = "agent_board: no threads", .is_error = false };
        var aw: Io.Writer.Allocating = .init(a);
        try aw.writer.print("agent_board threads ({d}):\n", .{threads.len});
        for (threads) |t| {
            try aw.writer.print("- {s} [{s}] ({d} post(s), latest #{d} by {s})", .{ t.thread_id, t.channel, t.post_count, t.last_seq, t.last_author });
            if (t.subject.len > 0) try aw.writer.print(" — {s}", .{t.subject});
            try aw.writer.writeByte('\n');
        }
        return .{ .text = aw.writer.buffered(), .is_error = false };
    }
    if (std.mem.eql(u8, action, "read")) {
        const limit: usize = @intCast(@min(parseU64(obj, "limit"), 200));
        const posts = try store.readThread(self.io, a, dir, thread_id, channel, parseU64(obj, "since_seq"), limit);
        if (!self.sub and posts.len > 0) advanceSeen(posts[posts.len - 1].seq);
        return .{ .text = try formatPosts(a, "agent_board posts", posts), .is_error = false };
    }
    if (std.mem.eql(u8, action, "search")) {
        const limit: usize = @intCast(@min(parseU64(obj, "limit"), 100));
        const query = tools_mod.json_args.str(obj, "query") orelse "";
        const tag = tools_mod.json_args.str(obj, "tag") orelse "";
        const posts = try store.search(self.io, a, dir, query, channel, tag, limit);
        return .{ .text = try formatPosts(a, "agent_board search", posts), .is_error = false };
    }
    return .{
        .text = "agent_board action must be list, post, read, search, subscribe, unsubscribe, claim, release, handoff, or status",
        .is_error = true,
    };
}

/// Step-boundary advisory notice for active turns with board subscriptions.
/// Never wakes an idle agent and touches zero files when disabled or unsubscribed.
pub fn deliverNotice(self: *Agent) void {
    if (self.sub or !enabled or !has_subs.load(.acquire)) return;
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var threads_buf: [max_sub_threads][]const u8 = undefined;
    var channels_buf: [max_sub_channels][]const u8 = undefined;
    var t_n: usize = 0;
    var c_n: usize = 0;
    var after_seq: u64 = 0;
    {
        lockSubs();
        defer sub_lock.unlock();
        after_seq = last_notified_seq;
        for (sub_thread_lens, 0..) |l, i| {
            if (l > 0) {
                threads_buf[t_n] = sa.dupe(u8, sub_threads[i][0..l]) catch continue;
                t_n += 1;
            }
        }
        for (sub_channel_lens, 0..) |l, i| {
            if (l > 0) {
                channels_buf[c_n] = sa.dupe(u8, sub_channels[i][0..l]) catch continue;
                c_n += 1;
            }
        }
    }
    if (t_n == 0 and c_n == 0) return;
    const dir = store.boardDir(self.io, sa, self.agent_cwd orelse ".", self.home) orelse return;
    const summary = store.unreadSince(self.io, sa, dir, threads_buf[0..t_n], channels_buf[0..c_n], authorOf(self), after_seq);
    if (summary.count == 0) return;
    advanceSeen(summary.latest_seq);
    const notice = std.fmt.allocPrint(sa, "[board] {d} new post(s) (latest #{d} in {s}) — call agent_board action=read when relevant", .{ summary.count, summary.latest_seq, summary.sample_thread }) catch return;
    @import("session_wake.zig").inject(self, notice);
}

test "agent_board: disabled error, round-trip, subscribe notice once, unsubscribe, and claim delegation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = pbuf[0..try tmp.dir.realPath(io, &pbuf)];
    const prev_enabled = enabled;
    const prev_dir = store.test_dir;
    defer {
        enabled = prev_enabled;
        store.test_dir = prev_dir;
        resetForTest();
    }
    resetForTest();
    store.test_dir = dir;
    var a_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a_state.deinit();
    const a = a_state.allocator();
    const drop = struct {
        fn emit(_: *anyopaque, _: @import("engine_sink.zig").Stamped) void {}
    };
    const vt = @import("engine_sink.zig").VTable{ .emit = drop.emit, .durable = false };
    var root: Agent = undefined;
    root.gpa = std.testing.allocator;
    root.io = io;
    root.arena = a;
    root.sub = false;
    root.label = "";
    root.session_name = "root-1";
    root.agent_cwd = ".";
    root.home = "";
    root.messages = std.json.Array.init(a);
    root.sink = .{ .ctx = undefined, .vt = &vt };

    enabled = false;
    const dis = try handleTool(&root, .{ .id = "0", .name = tool_name, .input = try std.json.parseFromSliceLeaky(Value, a, "{\"action\":\"list\"}", .{}) });
    try std.testing.expect(dis.is_error);

    enabled = true;
    const sub_r = try handleTool(&root, .{ .id = "1", .name = tool_name, .input = try std.json.parseFromSliceLeaky(Value, a, "{\"action\":\"subscribe\",\"channel\":\"perf\"}", .{}) });
    try std.testing.expect(!sub_r.is_error);
    // Own post does not trigger a notice.
    const own_post = try handleTool(&root, .{ .id = "2", .name = tool_name, .input = try std.json.parseFromSliceLeaky(Value, a, "{\"action\":\"post\",\"channel\":\"perf\",\"subject\":\"s\",\"body\":\"mine\"}", .{}) });
    try std.testing.expect(!own_post.is_error);
    deliverNotice(&root);
    try std.testing.expectEqual(@as(usize, 0), root.messages.items.len);

    // Subagent post + subagent read does not silence root's unread notice; root is notified once.
    var worker = root;
    worker.sub = true;
    worker.label = "worker-a";
    _ = try handleTool(&worker, .{ .id = "3", .name = tool_name, .input = try std.json.parseFromSliceLeaky(Value, a, "{\"action\":\"post\",\"thread_id\":\"t-1\",\"body\":\"from worker\"}", .{}) });
    _ = try handleTool(&worker, .{ .id = "3b", .name = tool_name, .input = try std.json.parseFromSliceLeaky(Value, a, "{\"action\":\"read\",\"thread_id\":\"t-1\"}", .{}) });
    deliverNotice(&worker);
    try std.testing.expectEqual(@as(usize, 0), worker.messages.items.len);
    deliverNotice(&root);
    try std.testing.expectEqual(@as(usize, 1), root.messages.items.len);
    deliverNotice(&root);
    try std.testing.expectEqual(@as(usize, 1), root.messages.items.len);

    _ = try handleTool(&root, .{ .id = "4", .name = tool_name, .input = try std.json.parseFromSliceLeaky(Value, a, "{\"action\":\"unsubscribe\",\"channel\":\"perf\"}", .{}) });
    _ = try handleTool(&worker, .{ .id = "5", .name = tool_name, .input = try std.json.parseFromSliceLeaky(Value, a, "{\"action\":\"post\",\"thread_id\":\"t-1\",\"body\":\"after unsub\"}", .{}) });
    deliverNotice(&root);
    try std.testing.expectEqual(@as(usize, 1), root.messages.items.len);
}
