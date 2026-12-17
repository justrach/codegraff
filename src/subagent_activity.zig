//! Bounded child activity, independent of the parent's prompt/stdout lifetime.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const sink = @import("engine_sink.zig");
const util = @import("util.zig");
const proc = @import("proc_identity.zig");
const private_file: Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600);
const private_dir: Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_dir else .fromMode(0o700);
pub const max_events = 96;
pub const max_text = 2048;
pub const file_limit = 2 * 1024 * 1024;
/// Every publish rewrites the whole snapshot (up to `max_events` events of
/// `max_text` bytes each), and tool calls used to force one apiece, so a busy
/// sub-agent rewrote hundreds of KB a second (#1640). Publishes are spaced so
/// they average at most this many bytes a second; status changes still force.
pub const publish_bytes_per_sec = 32 * 1024;
pub const min_publish_interval_ms = 500;
pub const max_publish_interval_ms = 3000;

/// How long after a publish of `snapshot_bytes` the next unforced one waits.
pub fn publishIntervalMs(snapshot_bytes: usize) i64 {
    const spaced: i64 = @intCast(@min(snapshot_bytes * 1000 / publish_bytes_per_sec, max_publish_interval_ms));
    return @max(spaced, min_publish_interval_ms);
}
/// Measurements since this recorder started, not inferred from the bounded
/// event tail. A path names the latest call's input, never a claimed edit.
pub const Progress = struct {
    startedAt: i64,
    toolCalls: usize = 0,
    lastTool: ?[]const u8 = null,
    lastPath: ?[]const u8 = null,

    pub fn elapsedMs(self: Progress, at: i64) u64 {
        return @intCast(@max(0, at -| self.startedAt));
    }

    /// Borrow event strings only for the duration of a publish. No pointers
    /// retained across ring eviction, and no command or result in the index.
    fn withLastCall(self: Progress, events: []const Event) Progress {
        var p = self;
        var i = events.len;
        while (i > 0) {
            i -= 1;
            const e = events[i];
            if (!std.mem.eql(u8, e.type, "tool_call")) continue;
            if (e.name.len > 0) p.lastTool = e.name;
            if ((e.input_key == .path or e.input_key == .file) and e.text.len > 0 and e.text.len <= 256) p.lastPath = e.text;
            break;
        }
        return p;
    }
};

pub const Meta = struct {
    id: []const u8,
    label: []const u8,
    task: []const u8,
    provider: []const u8 = "",
    model: []const u8 = "",
    status: []const u8 = "working",
    updatedAt: i64 = 0,
    truncated: bool = false,
    progress: ?Progress = null,

    pub fn elapsedMs(self: Meta, now: i64) ?u64 {
        const p = self.progress orelse return null;
        return p.elapsedMs(if (std.mem.eql(u8, self.status, "working")) now else self.updatedAt);
    }
};
pub const InputKey = enum { path, file, command, url, description };
pub const Event = struct { type: []const u8, id: []const u8 = "", name: []const u8 = "", text: []const u8 = "", is_error: bool = false, input_key: InputKey = .description };
pub const Snapshot = struct { agent: Meta, events: []const Event, response: []const u8 };
pub fn directory(buf: []u8, pid: i32, start_id: u64) ![]const u8 {
    return std.fmt.bufPrint(buf, "activity-{d}-{x}", .{ pid, start_id });
}
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

pub fn requestInterrupt(io: Io, dir: Io.Dir, id: []const u8) !void {
    if (!validId(id)) return error.InvalidChildId;
    var buf: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "{s}.cancel", .{id});
    var f = try dir.createFile(io, name, .{});
    f.close(io);
}

pub fn interruptRequested(io: Io, dir: Io.Dir, id: []const u8) bool {
    var buf: [80]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "{s}.cancel", .{id}) catch return false;
    _ = dir.statFile(io, name, .{}) catch return false;
    return true;
}

pub fn requestSteer(io: Io, dir: Io.Dir, id: []const u8, text: []const u8) !void {
    if (!validId(id)) return error.InvalidChildId;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > @import("subagent_feedback.zig").max_message_bytes or !std.unicode.utf8ValidateSlice(trimmed)) return error.InvalidMessage;
    // If this process owns the live subagent, enqueue directly into its Inbox too.
    _ = @import("subagent_steer.zig").enqueueBySubId(io, id, trimmed);
    var buf: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "{s}.steer", .{id});
    var f = try dir.createFileAtomic(io, name, .{ .permissions = private_file, .replace = true });
    defer f.deinit(io);
    try f.file.writeStreamingAll(io, trimmed);
    try f.replace(io);
}

pub fn takeSteer(a: A, io: Io, dir: Io.Dir, id: []const u8) ?[]u8 {
    if (!validId(id)) return null;
    var buf: [80]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "{s}.steer", .{id}) catch return null;
    const bytes = dir.readFileAlloc(io, name, a, .limited(@import("subagent_feedback.zig").max_message_bytes)) catch return null;
    dir.deleteFile(io, name) catch {};
    return bytes;
}
pub fn cleanup(io: Io, registry: Io.Dir, pid: i32, start_id: u64) void {
    var buf: [80]u8 = undefined;
    registry.deleteTree(io, directory(&buf, pid, start_id) catch return) catch {};
}
/// Returns the bytes written.
fn writeAtomic(io: Io, a: A, dir: Io.Dir, name: []const u8, value: anytype) !usize {
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(bytes);
    var f = try dir.createFileAtomic(io, name, .{ .permissions = private_file, .replace = true });
    defer f.deinit(io);
    try f.file.writeStreamingAll(io, bytes);
    try f.replace(io);
    return bytes.len;
}

pub const Recorder = struct {
    a: A,
    io: Io,
    dir: Io.Dir,
    meta: Meta,
    events: std.ArrayList(Event) = .empty,
    mu: Io.Mutex = .init,
    last_write: i64 = 0,
    tool_calls: usize = 0,
    notices: @import("subagent_status.zig").Notices = .{},
    /// Size of the last snapshot written; spaces the next unforced publish.
    last_bytes: usize = 0,
    /// Snapshots written, for tests.
    writes: usize = 0,
    response: []const u8 = "",
    pub fn init(a: A, io: Io, registry_path: []const u8, id: []const u8, label: []const u8, task: []const u8) !Recorder {
        if (!validId(id)) return error.InvalidChildId;
        var registry = try Io.Dir.cwd().openDir(io, registry_path, .{});
        defer registry.close(io);
        const self = proc.selfRecord(io);
        var buf: [80]u8 = undefined;
        const name = try directory(&buf, self.pid, self.start_id);
        registry.createDir(io, name, private_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const dir = try registry.openDir(io, name, .{ .iterate = true });
        var result: Recorder = .{ .a = a, .io = io, .dir = dir, .meta = .{ .id = id, .label = util.utf8Prefix(label, 256), .task = util.utf8Prefix(task, 2048) } };
        result.publish(true);
        return result;
    }
    pub fn deinit(self: *Recorder) void {
        if (std.mem.eql(u8, self.meta.status, "working")) self.finish(false, "Sub-agent ended before producing a report.");
        for (self.events.items) |event| self.freeEvent(event);
        self.events.deinit(self.a);
        self.dir.close(self.io);
    }
    /// Identity strings are borrowed for the recorder's run lifetime, like label/task.
    pub fn setModel(self: *Recorder, provider: []const u8, model: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.meta.provider = util.utf8Prefix(provider, 256);
        self.meta.model = util.utf8Prefix(model, 256);
        self.publish(true);
    }
    pub fn engineSink(self: *Recorder) sink.EngineSink {
        return .{ .ctx = self, .vt = &vtable };
    }
    const vtable: sink.VTable = .{ .emit = emit, .durable = false };
    fn emit(ctx: *anyopaque, stamped: sink.Stamped) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (interruptRequested(self.io, self.dir, self.meta.id) and std.mem.eql(u8, self.meta.status, "working")) {
            self.meta.status = "failed";
            self.response = "Interrupted.";
            self.publish(true);
            return;
        }
        if (takeSteer(self.a, self.io, self.dir, self.meta.id)) |steered| {
            defer self.a.free(steered);
            _ = @import("subagent_steer.zig").enqueueBySubId(self.io, self.meta.id, steered);
        }
        const ev: Event = switch (stamped.event) {
            .reasoning_delta => |v| .{ .type = "reasoning", .text = v.text },
            .text_delta => |v| .{ .type = "text", .text = v.text },
            .tool_call_announced => |v| .{ .type = "tool_call", .id = v.id, .name = v.name, .text = inputTitle(v.input), .input_key = inputKey(v.input) },
            .tool_result => |v| .{ .type = "tool_result", .id = v.id, .name = v.name, .text = v.text, .is_error = v.is_error or v.cancelled },
            .tool_rejected => |v| .{ .type = "tool_result", .id = v.id, .name = v.name, .text = v.message, .is_error = true },
            else => return,
        };
        self.append(ev) catch return;
        self.publish(false);
    }
    fn inputTitle(input: std.json.Value) []const u8 {
        if (input != .object) return "";
        return util.strFieldObj(input.object, @tagName(inputKey(input))) orelse "";
    }
    fn inputKey(input: std.json.Value) InputKey {
        if (input != .object) return .description;
        inline for (std.meta.tags(InputKey)) |key| {
            if (util.strFieldObj(input.object, @tagName(key)) != null) return key;
        }
        return .description;
    }
    fn freeEvent(self: *Recorder, event: Event) void {
        self.a.free(event.id);
        self.a.free(event.name);
        self.a.free(event.text);
    }
    pub fn append(self: *Recorder, ev: Event) !void {
        const text = util.utf8Prefix(ev.text, max_text);
        if (text.len < ev.text.len) self.meta.truncated = true;
        if ((std.mem.eql(u8, ev.type, "text") or std.mem.eql(u8, ev.type, "reasoning")) and self.events.items.len > 0) {
            const last = &self.events.items[self.events.items.len - 1];
            if (std.mem.eql(u8, last.type, ev.type) and last.text.len + text.len <= max_text) {
                const combined = try std.mem.concat(self.a, u8, &.{ last.text, text });
                self.a.free(last.text);
                last.text = combined;
                return;
            }
        }
        const id = try self.a.dupe(u8, util.utf8Prefix(ev.id, 128));
        errdefer self.a.free(id);
        const name = try self.a.dupe(u8, util.utf8Prefix(ev.name, 128));
        errdefer self.a.free(name);
        const owned = try self.a.dupe(u8, text);
        errdefer self.a.free(owned);
        if (self.events.items.len == max_events) {
            self.freeEvent(self.events.orderedRemove(0));
            self.meta.truncated = true;
        }
        try self.events.append(self.a, .{ .type = ev.type, .id = id, .name = name, .text = owned, .is_error = ev.is_error, .input_key = ev.input_key });
        if (std.mem.eql(u8, ev.type, "tool_call")) self.tool_calls += 1;
    }
    pub fn finish(self: *Recorder, ok: bool, report: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const interrupted = interruptRequested(self.io, self.dir, self.meta.id);
        self.meta.status = if (interrupted or !ok) "failed" else "completed";
        self.response = util.utf8Prefix(if (interrupted) "Interrupted." else report, 32768);
        if (self.response.len != report.len) self.meta.truncated = true;
        self.publish(true);
        self.prune();
        self.response = ""; // report belongs to the worker's arena
    }
    fn prune(self: *Recorder) void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        var completed: std.ArrayList(Meta) = .empty;
        var it = self.dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".meta")) continue;
            const bytes = self.dir.readFileAlloc(self.io, entry.name, a, .limited(16384)) catch continue;
            const meta = std.json.parseFromSliceLeaky(Meta, a, bytes, .{}) catch continue;
            if (!validId(meta.id) or std.mem.eql(u8, meta.status, "working")) continue;
            completed.append(a, meta) catch return;
        }
        @import("stable_sort.zig").sort(Meta, completed.items, {}, struct {
            fn less(_: void, x: Meta, y: Meta) bool {
                return x.updatedAt > y.updatedAt;
            }
        }.less);
        for (completed.items[@min(64, completed.items.len)..]) |meta| {
            var buf: [100]u8 = undefined;
            self.dir.deleteFile(self.io, std.fmt.bufPrint(&buf, "{s}.meta", .{meta.id}) catch continue) catch {};
            self.dir.deleteFile(self.io, std.fmt.bufPrint(&buf, "{s}.json", .{meta.id}) catch continue) catch {};
        }
    }
    fn publish(self: *Recorder, force: bool) void {
        const now = util.unixMs(self.io);
        if (!force and now - self.last_write < publishIntervalMs(self.last_bytes)) return;
        self.meta.updatedAt = now;
        if (self.meta.progress == null) self.meta.progress = .{ .startedAt = now };
        self.meta.progress.?.toolCalls = self.tool_calls;
        var meta = self.meta;
        meta.progress = meta.progress.?.withLastCall(self.events.items);
        var buf: [100]u8 = undefined;
        const data_name = std.fmt.bufPrint(&buf, "{s}.json", .{self.meta.id}) catch return;
        const written = writeAtomic(self.io, self.a, self.dir, data_name, Snapshot{ .agent = meta, .events = self.events.items, .response = self.response }) catch return;
        const meta_name = std.fmt.bufPrint(&buf, "{s}.meta", .{self.meta.id}) catch return;
        _ = writeAtomic(self.io, self.a, self.dir, meta_name, meta) catch return;
        self.last_write = now;
        self.last_bytes = written;
        self.writes += 1;
        if (!force) self.notices.publish(self.io, meta);
    }
};

/// Disabled when the parent has no local presence (including lean eval runs).
pub fn start(a: A, io: Io, id: []const u8, label: []const u8, task: []const u8) ?Recorder {
    const dir = @import("presence.zig").registryPath() orelse return null;
    return Recorder.init(a, io, dir, id, label, task) catch null;
}

test "cancel file marks a working child interrupted even if it later finishes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var r: Recorder = .{ .a = std.testing.allocator, .io = io, .dir = try tmp.dir.openDir(io, ".", .{ .iterate = true }), .meta = .{ .id = "child", .label = "test", .task = "test" } };
    defer r.deinit();
    try requestInterrupt(io, r.dir, "child");
    try std.testing.expect(interruptRequested(io, r.dir, "child"));
    r.finish(true, "I still wrote a report.");
    try std.testing.expectEqualStrings("failed", r.meta.status);
}

test "child activity publishes are spaced by snapshot size, not forced per tool call" {
    try std.testing.expectEqual(@as(i64, min_publish_interval_ms), publishIntervalMs(0));
    try std.testing.expectEqual(@as(i64, min_publish_interval_ms), publishIntervalMs(8 * 1024));
    try std.testing.expectEqual(@as(i64, 2000), publishIntervalMs(64 * 1024));
    try std.testing.expectEqual(@as(i64, max_publish_interval_ms), publishIntervalMs(200 * 1024));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r: Recorder = .{ .a = std.testing.allocator, .io = std.testing.io, .dir = try tmp.dir.openDir(std.testing.io, ".", .{}), .meta = .{ .id = "child", .label = "test", .task = "test", .status = "completed" } };
    defer r.deinit();
    // A burst of tool calls is one publish, not two per call.
    const child_sink = r.engineSink();
    for (0..40) |_| {
        child_sink.emit(std.testing.io, .{ .tool_call_announced = .{ .name = "read_file", .input = .null } });
        child_sink.emit(std.testing.io, .{ .tool_result = .{ .name = "read_file", .text = "ok", .is_error = false, .ms = 1 } });
    }
    try std.testing.expectEqual(@as(usize, 80), r.events.items.len);
    try std.testing.expectEqual(@as(usize, 1), r.writes);
    r.publish(true);
    try std.testing.expectEqual(@as(usize, 2), r.writes);
}

test "child activity coalesces deltas and bounds retained events and text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r: Recorder = .{ .a = std.testing.allocator, .io = std.testing.io, .dir = try tmp.dir.openDir(std.testing.io, ".", .{}), .meta = .{ .id = "child", .label = "test", .task = "test", .status = "completed" } };
    defer r.deinit();
    try r.append(.{ .type = "text", .text = "one" });
    try r.append(.{ .type = "text", .text = "two" });
    try std.testing.expectEqualStrings("onetwo", r.events.items[0].text);
    for (0..200) |_| try r.append(.{ .type = "tool_call", .id = "call", .name = "read_file" });
    try std.testing.expectEqual(max_events, r.events.items.len);
    try std.testing.expect(r.meta.truncated);
    try std.testing.expect(!validId("../elsewhere"));
    try std.testing.expect(validId("sa-001-abc"));
    var identity: [257]u8 = undefined;
    @memset(identity[0..255], 'a');
    @memcpy(identity[255..], "é");
    r.setModel(&identity, &identity);
    try std.testing.expectEqual(@as(usize, 255), r.meta.provider.len);
    try std.testing.expectEqualStrings(identity[0..255], r.meta.model);
    const legacy = try std.json.parseFromSlice(Meta, std.testing.allocator, "{\"id\":\"old-child\",\"label\":\"Old\",\"task\":\"Review\"}", .{});
    defer legacy.deinit();
    try std.testing.expectEqualStrings("", legacy.value.provider);
    try std.testing.expectEqualStrings("", legacy.value.model);
    try std.testing.expect(legacy.value.elapsedMs(1000) == null);
}

test "worker progress: recorder counts survive eviction, path stays with the last call" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Recorder.init(std.testing.allocator, io, try tmp.dir.realPathFileAlloc(io, ".", a), "child", "Plan", "Inspect");
    defer r.deinit();
    for (0..max_events) |_| try r.append(.{ .type = "tool_call", .name = "read_file" });
    try r.append(.{ .type = "tool_call", .name = "read_file", .text = "src/a.zig", .input_key = .path });
    try r.append(.{ .type = "tool_result", .name = "read_file", .text = "body" });
    r.publish(true);
    const row = (try @import("acp_agent_activity.zig").list(a, io, r.dir))[0];
    try std.testing.expect(row.truncated);
    const p = row.progress.?;
    try std.testing.expectEqual(max_events + 1, p.toolCalls);
    try std.testing.expectEqualStrings("read_file", p.lastTool.?);
    try std.testing.expectEqualStrings("src/a.zig", p.lastPath.?);
    try std.testing.expectEqual(@as(u64, 2100), row.elapsedMs(p.startedAt + 2100).?);
    try r.append(.{ .type = "tool_call", .name = "bash", .text = "private command", .input_key = .command });
    r.finish(true, "report");
    const final = (try @import("terminal_workers.zig").snapshot(a, io, r.dir, "child")).agent;
    try std.testing.expectEqualStrings("bash", final.progress.?.lastTool.?);
    try std.testing.expect(final.progress.?.lastPath == null);
    try std.testing.expectEqual(final.elapsedMs(final.updatedAt), final.elapsedMs(final.updatedAt + 5000));
}

test "worker progress: pulses require changed activity, stay one line and fit a narrow terminal" {
    const status = @import("subagent_status.zig");
    var notices: status.Notices = .{};
    var meta: Meta = .{ .id = "child", .label = "Plan", .task = "", .updatedAt = 5000, .progress = .{ .startedAt = 1000, .toolCalls = 1, .lastTool = "read_file", .lastPath = "src/界.zig" } };
    try std.testing.expect(!notices.due(meta));
    meta.updatedAt = 17000;
    try std.testing.expect(notices.due(meta));
    var line = status.Line.init(80);
    line.progress(meta, meta.updatedAt);
    try std.testing.expectEqualStrings("Plan · working 16s · 1 tool call · last read_file src/界.zig · /workers", line.text());
    meta.updatedAt += 90000;
    try std.testing.expect(!notices.due(meta));
    meta.progress.?.toolCalls += 1;
    try std.testing.expect(notices.due(meta));
    meta.label = "bad\nlabel";
    meta.progress.?.lastPath = "bad\x1b[2J";
    for (0..120) |cols| {
        line = status.Line.init(cols);
        line.progress(meta, meta.updatedAt);
        try std.testing.expect(std.unicode.utf8ValidateSlice(line.text()));
        try std.testing.expect(std.mem.indexOfAny(u8, line.text(), "\n\x1b") == null);
        try std.testing.expect(try std.unicode.utf8CountCodepoints(line.text()) <= cols -| 1);
    }
}

test "frontendless child SSE reaches its own activity sink and final snapshot" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var recorder = try Recorder.init(a, io, root, "child-one", "Review", "Check the boundary");
    defer recorder.deinit();
    recorder.setModel("provider-a", "resolved-model-a");
    // Identity is visible before any engine event, despite the publish throttle.
    inline for (.{ "child-one.meta", "child-one.json" }) |name| {
        const identity_bytes = try recorder.dir.readFileAlloc(io, name, a, .limited(file_limit));
        defer a.free(identity_bytes);
        const T = if (comptime std.mem.endsWith(u8, name, ".meta")) Meta else Snapshot;
        const identity = try std.json.parseFromSlice(T, a, identity_bytes, .{});
        defer identity.deinit();
        const meta = if (T == Meta) identity.value else identity.value.agent;
        try std.testing.expectEqualStrings("provider-a", meta.provider);
        try std.testing.expectEqualStrings("resolved-model-a", meta.model);
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var agent: @import("agent.zig").Agent = .{
        .gpa = a,
        .arena = arena.allocator(),
        .io = io,
        .client = undefined,
        .out = null,
        .provider = .{ .id = "test", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "test", .context = 0 },
        .messages = std.json.Array.init(arena.allocator()),
        .sub = true,
        .label = "Review",
        .sink = recorder.engineSink(),
    };
    @import("agent_stream.zig").printDelta(&agent, "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Checking the input\",\"content\":\"I found the boundary\"}}]}");
    try std.testing.expectEqual(@as(usize, 2), recorder.events.items.len);
    try std.testing.expectEqualStrings("reasoning", recorder.events.items[0].type);
    try std.testing.expectEqualStrings("text", recorder.events.items[1].type);
    const call: @import("tools.zig").ToolCall = .{ .id = "call-one", .name = "read_file", .input = .null };
    try @import("agent_tools.zig").sayToolUse(&agent, call);
    @import("agent_tools.zig").sayToolResult(&agent, call, .{ .text = "contents", .is_error = false });
    recorder.finish(true, "Review finished");
    const bytes = try recorder.dir.readFileAlloc(io, "child-one.json", a, .limited(file_limit));
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(Snapshot, a, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("provider-a", parsed.value.agent.provider);
    try std.testing.expectEqualStrings("resolved-model-a", parsed.value.agent.model);
    try std.testing.expectEqualStrings("completed", parsed.value.agent.status);
    try std.testing.expectEqualStrings("Review finished", parsed.value.response);
    try std.testing.expectEqual(@as(usize, 4), parsed.value.events.len);
}

test "child retention preserves working children and removes oldest completed snapshots" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r: Recorder = .{ .a = a, .io = io, .dir = try tmp.dir.openDir(io, ".", .{ .iterate = true }), .meta = .{ .id = "working", .label = "Working", .task = "Review" } };
    defer r.deinit();
    r.publish(true);
    for (0..70) |i| {
        var id_buf: [64]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "completed-{d}", .{i});
        var file_buf: [80]u8 = undefined;
        _ = try writeAtomic(io, a, r.dir, try std.fmt.bufPrint(&file_buf, "{s}.meta", .{id}), Meta{ .id = id, .label = "Done", .task = "Review", .status = "completed", .updatedAt = @intCast(i) });
        try r.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&file_buf, "{s}.json", .{id}), .data = "{}" });
    }
    r.prune();
    try std.testing.expectError(error.FileNotFound, r.dir.openFile(io, "completed-0.json", .{}));
    const kept = try r.dir.openFile(io, "completed-69.json", .{});
    kept.close(io);
    const working = try r.dir.openFile(io, "working.json", .{});
    working.close(io);
    var count: usize = 0;
    var it = r.dir.iterate();
    while (try it.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".meta")) {
        count += 1;
    };
    try std.testing.expectEqual(@as(usize, 65), count);
}
