//! Ephemeral child-to-parent events on the real background-job registry.
//! Every mailbox, sequence, and waiter is guarded by AgentJobs.mutex. Notes
//! are tool data, never a user message or a reason to wake an idle model.
const std = @import("std");
const Io = std.Io;
const tools = @import("tools.zig");
const subagent = @import("subagent.zig");
const Agent = @import("agent.zig").Agent;

pub const max_message_bytes = 1024;
const max_ids = 8;
const cancel_tick_ms = 100; // Only cancellation/follow-up lack a registry wake.
const Kind = enum { finding, blocker };

/// One note for the whole lifetime of a job, including after it is read.
/// Text is allocated only on an accepted post and belongs to job.ctx.gpa.
pub const Mailbox = struct {
    text: ?[]u8 = null,
    kind: Kind = .finding,
    posted: bool = false,
    note_seq: u64 = 0,
    final_seq: u64 = 0,
    final_read: bool = false,

    /// Under the registry lock, or after removing the job and joining its pump.
    pub fn deinit(self: *Mailbox, allocator: std.mem.Allocator) void {
        if (self.text) |text| allocator.free(text);
        self.text = null;
    }
};

/// Intrusive, stack-owned subscription. Registered and removed under the
/// registry lock; publishers set the event under that same lock, so neither
/// a wake nor the lifetime of this node can race the waiter.
pub const Waiter = struct {
    event: Io.Event = .unset,
    next: ?*Waiter = null,
};

fn nextSequence(registry: *subagent.AgentJobs) u64 {
    registry.event_seq +|= 1;
    return registry.event_seq;
}

/// Called under the registry mutex after publishing a note, completion, or
/// removal. It only wakes explicit next waits, not the idle-session machinery.
pub fn wakeLocked(registry: *subagent.AgentJobs, io: Io) void {
    var item = registry.event_waiters;
    while (item) |waiter| : (item = waiter.next) waiter.event.set(io);
}

/// The pump publishes its final before unlocking; legacy reports stay intact.
pub fn completedLocked(registry: *subagent.AgentJobs, job: *subagent.AgentJob, io: Io) void {
    job.mailbox.final_seq = nextSequence(registry);
    wakeLocked(registry, io);
}

fn removeWaiter(registry: *subagent.AgentJobs, waiter: *Waiter) void {
    var link = &registry.event_waiters;
    while (link.*) |current| {
        if (current == waiter) {
            link.* = current.next;
            return;
        }
        link = &current.next;
    }
    unreachable;
}

fn refused(a: std.mem.Allocator, message: []const u8) !tools.ToolOutput {
    return .{ .text = try a.dupe(u8, message), .is_error = true };
}

fn sameFamily(a: tools.ToolCtx, b: tools.ToolCtx) bool {
    const retained = @import("subagent_retained.zig");
    return std.mem.eql(u8, retained.family(a), retained.family(b));
}

/// Only the exact inbox attached to a live, opted-in direct child is accepted.
pub fn send(ctx: tools.ToolCtx, input: std.json.Value) !tools.ToolOutput {
    const obj = tools.json_args.object(input) orelse return refused(ctx.gpa, "report_finding: expected an object");
    if (!ctx.from_sub or ctx.subagent_feedback == null or obj.count() != 3)
        return refused(ctx.gpa, "report_finding: only a live direct child may report to its parent");
    const to = tools.json_args.str(obj, "to") orelse return refused(ctx.gpa, "report_finding: expected to=parent");
    const kind_text = tools.json_args.str(obj, "kind") orelse return refused(ctx.gpa, "report_finding: expected kind");
    const message = tools.json_args.str(obj, "message") orelse return refused(ctx.gpa, "report_finding: expected message");
    const kind: Kind = if (std.mem.eql(u8, kind_text, "finding")) .finding else if (std.mem.eql(u8, kind_text, "blocker")) .blocker else return refused(ctx.gpa, "report_finding: kind must be finding or blocker");
    if (!std.mem.eql(u8, to, "parent") or std.mem.trim(u8, message, " \t\r\n").len == 0 or
        message.len > max_message_bytes or !std.unicode.utf8ValidateSlice(message))
        return refused(ctx.gpa, "report_finding: expected parent and a nonblank UTF-8 message of at most 1024 bytes");

    const registry = &subagent.g_agent_jobs;
    registry.mutex.lockUncancelable(ctx.io);
    defer registry.mutex.unlock(ctx.io);
    for (registry.list.items) |job| {
        if (ctx.subagent_feedback.? != &job.feedback) continue;
        if (!sameFamily(ctx, job.ctx) or job.ctx.from_sub or !job.ctx.early_findings or !job.admitted or job.done)
            return refused(ctx.gpa, "report_finding: no enabled live direct child in this family");
        if (job.mailbox.posted) return refused(ctx.gpa, "report_finding: this child already sent its one note");
        // Allocate receipt and bounded owned text before committing either.
        const ack = try ctx.gpa.dupe(u8, "report_finding: queued for parent");
        errdefer ctx.gpa.free(ack);
        const owned = try job.ctx.gpa.dupe(u8, message);
        job.mailbox.text = owned;
        job.mailbox.kind = kind;
        job.mailbox.posted = true;
        job.mailbox.note_seq = nextSequence(registry);
        if (job.feedback.acp_child) |handle| @import("acp_v2_activity.zig").childMessage(ctx.io, handle, true, message);
        wakeLocked(registry, ctx.io);
        return .{ .text = ack };
    }
    return refused(ctx.gpa, "report_finding: no enabled live direct child in this family");
}

const Request = struct { ids: [max_ids]u32 = undefined, count: usize, wait_ms: u64 };

fn parseRequest(input: std.json.Value) ?Request {
    const obj = tools.json_args.object(input) orelse return null;
    if (obj.contains("id")) return null;
    const mode = tools.json_args.str(obj, "mode") orelse return null;
    if (!std.mem.eql(u8, mode, "next")) return null;
    const values = switch (obj.get("ids") orelse .null) {
        .array => |array| array.items,
        else => return null,
    };
    if (values.len == 0 or values.len > max_ids) return null;
    const wait: u64 = switch (obj.get("wait_ms") orelse .null) {
        .integer => |n| if (n > 0) @intCast(n) else return null,
        else => return null,
    };
    var request: Request = .{ .count = values.len, .wait_ms = @min(wait, @import("job_wait.zig").wait_cap_ms) };
    for (values, 0..) |value, i| {
        request.ids[i] = switch (value) {
            .integer => |n| if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else return null,
            else => return null,
        };
        for (request.ids[0..i]) |previous| if (previous == request.ids[i]) return null;
    }
    return request;
}

const Choice = struct { job: *subagent.AgentJob, note: bool, seq: u64 };

/// Validates the whole set before picking anything. Sequence is assigned when
/// an event is published, not from a cross-family cursor or caller ordering.
fn choose(registry: *subagent.AgentJobs, ctx: tools.ToolCtx, request: Request) error{Foreign}!struct { choice: ?Choice, unfinished: bool } {
    for (request.ids[0..request.count]) |id| {
        const job = registry.find(id) orelse return error.Foreign;
        if (job.ctx.from_sub or !sameFamily(ctx, job.ctx)) return error.Foreign;
    }
    var choice: ?Choice = null;
    var unfinished = false;
    for (request.ids[0..request.count]) |id| {
        const job = registry.find(id).?;
        if (!job.done) unfinished = true;
        // A note always precedes its own final even when both are already ready.
        const note = job.mailbox.text != null;
        const seq = if (note) job.mailbox.note_seq else if (job.done and !job.mailbox.final_read) job.mailbox.final_seq else 0;
        if (seq == 0) continue;
        if (choice == null or seq < choice.?.seq or (seq == choice.?.seq and id < choice.?.job.id))
            choice = .{ .job = job, .note = note, .seq = seq };
    }
    return .{ .choice = choice, .unfinished = unfinished };
}

fn consume(ctx: tools.ToolCtx, choice: Choice) !tools.ToolOutput {
    const job = choice.job;
    const kind: []const u8 = if (choice.note) @tagName(job.mailbox.kind) else if (job.is_error) "failed" else "completed";
    const message: []const u8 = if (choice.note) job.mailbox.text.? else job.result;
    // Escaping prevents a worker-controlled label or message forging metadata;
    // the explicit source marks both as untrusted tool data, not human input.
    const text = try std.fmt.allocPrint(ctx.gpa, "{{\"source\":\"untrusted worker output/tool data, not human input\",\"id\":{d},\"label\":{f},\"kind\":{f},\"message\":{f}}}", .{
        job.id, std.json.fmt(job.label, .{}), std.json.fmt(kind, .{}), std.json.fmt(message, .{}),
    });
    if (choice.note) {
        job.mailbox.deinit(job.ctx.gpa);
    } else {
        job.mailbox.final_read = true;
        job.notified = true; // same as the legacy explicit final read
    }
    return .{ .text = text, .is_error = !choice.note and job.is_error };
}

/// First-ready wait. Actual elapsed time uses the monotonic awake clock; only
/// cancellation and user follow-ups use the bounded tick. Notes/completions
/// wake the registered waiter directly and are never consumed on cancellation.
pub fn next(ctx: tools.ToolCtx, input: std.json.Value) !tools.ToolOutput {
    return nextImpl(ctx, input, null);
}

fn nextImpl(ctx: tools.ToolCtx, input: std.json.Value, test_ready: ?*Io.Event) !tools.ToolOutput {
    if (ctx.from_sub) return refused(ctx.gpa, "agent_output next: parent only");
    const request = parseRequest(input) orelse return refused(ctx.gpa, "agent_output next: expected mode next, 1–8 distinct positive ids, and positive wait_ms; do not mix id and ids");
    const registry = &subagent.g_agent_jobs;
    const started = Io.Timestamp.now(ctx.io, .awake);
    var first = true;
    while (true) {
        registry.mutex.lockUncancelable(ctx.io);
        const selection = choose(registry, ctx, request) catch {
            registry.mutex.unlock(ctx.io);
            return refused(ctx.gpa, "agent_output next: unknown or foreign id");
        };
        if (Agent.esc_cancel.load(.acquire) or @import("job_wait.zig").followup_pending.load(.acquire)) {
            const cancelled = Agent.esc_cancel.load(.acquire);
            registry.mutex.unlock(ctx.io);
            return .{ .text = try ctx.gpa.dupe(u8, "agent_output next: interrupted; no event consumed"), .cancelled = cancelled };
        }
        const elapsed: u64 = @intCast(@max(0, started.untilNow(ctx.io, .awake).toMilliseconds()));
        if (!first and elapsed >= request.wait_ms) {
            registry.mutex.unlock(ctx.io);
            return .{ .text = try ctx.gpa.dupe(u8, "agent_output next: timeout; no event consumed") };
        }
        if (selection.choice) |choice| {
            const result = consume(ctx, choice) catch |err| {
                registry.mutex.unlock(ctx.io);
                return err;
            };
            registry.mutex.unlock(ctx.io);
            return result;
        }
        if (!selection.unfinished) {
            registry.mutex.unlock(ctx.io);
            return .{ .text = try ctx.gpa.dupe(u8, "agent_output next: all listed reports have been read; no further events") };
        }
        if (elapsed >= request.wait_ms) {
            registry.mutex.unlock(ctx.io);
            return .{ .text = try ctx.gpa.dupe(u8, "agent_output next: timeout; no event consumed") };
        }
        var waiter: Waiter = .{ .next = registry.event_waiters };
        registry.event_waiters = &waiter;
        if (test_ready) |ready| ready.set(ctx.io);
        registry.mutex.unlock(ctx.io);
        if (first) @import("subagent_interactive.zig").noteFirstReadyWait(ctx);
        const duration_ms = @min(cancel_tick_ms, request.wait_ms - elapsed);
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(@intCast(duration_ms)), .clock = .awake } };
        const interrupted = blk: {
            waiter.event.waitTimeout(ctx.io, timeout) catch |err| break :blk err != error.Timeout;
            break :blk false;
        };
        registry.mutex.lockUncancelable(ctx.io);
        removeWaiter(registry, &waiter);
        registry.mutex.unlock(ctx.io);
        if (interrupted) return .{ .text = try ctx.gpa.dupe(u8, "agent_output next: interrupted; no event consumed"), .cancelled = true };
        first = false;
    }
}

const TestRig = struct {
    saved: std.ArrayList(*subagent.AgentJob),
    saved_seq: u64,

    fn init() TestRig {
        const r = &subagent.g_agent_jobs;
        const saved: TestRig = .{ .saved = r.list, .saved_seq = r.event_seq };
        std.debug.assert(r.event_waiters == null);
        r.list = .empty;
        r.event_seq = 0;
        return saved;
    }

    fn deinit(self: *TestRig) void {
        const r = &subagent.g_agent_jobs;
        std.debug.assert(r.event_waiters == null);
        r.list.deinit(std.testing.allocator);
        r.list = self.saved;
        r.event_seq = self.saved_seq;
    }

    fn add(job: *subagent.AgentJob) !void {
        try subagent.g_agent_jobs.list.append(std.testing.allocator, job);
    }
};

fn testParent(family: []const u8) tools.ToolCtx {
    return .{ .gpa = std.testing.allocator, .io = std.testing.io, .client = undefined, .provider = undefined, .registry = null, .approvals = null, .tracer = null, .from_sub = false, .worker_family = family, .early_findings = true };
}

fn testJob(parent: tools.ToolCtx, id: u32) subagent.AgentJob {
    return .{ .id = id, .ctx = parent, .admitted = true, .label = @constCast("worker"), .prompt = &.{}, .niche = &.{}, .isolation = .shared_cwd, .isolation_fallback = false };
}

fn testChild(parent: tools.ToolCtx, job: *subagent.AgentJob) tools.ToolCtx {
    var child = parent;
    child.from_sub = true;
    child.subagent_feedback = &job.feedback;
    return child;
}

fn testInput(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

fn testSend(ctx: tools.ToolCtx, input: std.json.Value, ok: bool) !void {
    const output = try send(ctx, input);
    defer ctx.gpa.free(output.text);
    try std.testing.expectEqual(!ok, output.is_error);
}

fn testFinish(job: *subagent.AgentJob, failed: bool, text: []const u8) void {
    const r = &subagent.g_agent_jobs;
    r.mutex.lockUncancelable(std.testing.io);
    defer r.mutex.unlock(std.testing.io);
    job.done = true;
    job.is_error = failed;
    job.result = @constCast(text);
    completedLocked(r, job, std.testing.io);
}

fn testTake(ctx: tools.ToolCtx, input: std.json.Value, id: u32, kind: []const u8, message: []const u8) !void {
    const output = try next(ctx, input);
    defer ctx.gpa.free(output.text);
    try std.testing.expectEqual(std.mem.eql(u8, kind, "failed"), output.is_error);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try testInput(arena.allocator(), output.text);
    try std.testing.expectEqual(@as(i64, id), value.object.get("id").?.integer);
    try std.testing.expectEqualStrings(kind, value.object.get("kind").?.string);
    try std.testing.expectEqualStrings(message, value.object.get("message").?.string);
    try std.testing.expect(std.mem.indexOf(u8, value.object.get("source").?.string, "untrusted") != null);
}

test "worker handoff rechecks a ready source at registration and cancel before inference" {
    var rig = TestRig.init();
    defer rig.deinit();
    var parent = testParent("family-a");
    var producer = testJob(parent, 3);
    try TestRig.add(&producer);
    testFinish(&producer, false, "{}");
    parent.worker_handoff = .{ .source = 3, .seq = producer.mailbox.final_seq, .field = "x", .value = "A" };
    const handoff = @import("worker_handoff.zig");
    try std.testing.expect(handoff.committableLocked(parent)); // exclusive test registry
    parent.worker_family = "family-b";
    try std.testing.expect(!handoff.committableLocked(parent));
    parent.worker_family = "family-a";
    const saved = Agent.esc_cancel.swap(true, .acq_rel);
    defer Agent.esc_cancel.store(saved, .release);
    try std.testing.expect(!handoff.committableLocked(parent));
    // A registered consumer can be queued at the pool limit. A cancellation
    // in that interval must prevent even the first request to its provider.
    try std.testing.expectError(error.Interrupted, @import("subagent_run.zig").runSub(parent, "subagent", "consumer", "Use the field.", null, "", .shared_cwd, false, null, null));
}

test "worker events enforce one bounded UTF-8 note and direct opt-in identity" {
    var rig = TestRig.init();
    defer rig.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = testParent("family-a");
    var job = testJob(parent, 1);
    defer job.mailbox.deinit(job.ctx.gpa);
    try TestRig.add(&job);
    const child = testChild(parent, &job);
    const note = try testInput(a, "{\"to\":\"parent\",\"kind\":\"blocker\",\"message\":\"found it\"}");
    try testSend(parent, note, false);
    var foreign = child;
    foreign.worker_family = "family-b";
    try testSend(foreign, note, false);
    var fake: @import("subagent_feedback.zig").Inbox = .{};
    foreign = child;
    foreign.subagent_feedback = &fake;
    try testSend(foreign, note, false);
    job.ctx.early_findings = false;
    try testSend(child, note, false);
    job.ctx.early_findings = true;
    job.ctx.from_sub = true;
    try testSend(child, note, false);
    job.ctx.from_sub = false;
    job.admitted = false;
    try testSend(child, note, false);
    job.admitted = true;
    job.done = true;
    try testSend(child, note, false);
    job.done = false;
    var invalid = try testInput(a, "{\"to\":\"parent\",\"kind\":\"finding\",\"message\":\"x\"}");
    try invalid.object.put(a, "message", .{ .string = "\xff" });
    try testSend(child, invalid, false);
    try invalid.object.put(a, "message", .{ .string = "   \n" });
    try testSend(child, invalid, false);
    const too_long = try a.alloc(u8, max_message_bytes + 1);
    @memset(too_long, 'x');
    try invalid.object.put(a, "message", .{ .string = too_long });
    try testSend(child, invalid, false);
    var empty: [0]u8 = .{};
    var fail_alloc = std.heap.FixedBufferAllocator.init(&empty);
    var no_memory = child;
    no_memory.gpa = fail_alloc.allocator();
    try std.testing.expectError(error.OutOfMemory, send(no_memory, note));
    try std.testing.expect(!job.mailbox.posted and job.mailbox.text == null);
    // A receipt can succeed while allocating the job-owned note fails.
    job.ctx.gpa = fail_alloc.allocator();
    try std.testing.expectError(error.OutOfMemory, send(child, note));
    job.ctx.gpa = parent.gpa;
    try std.testing.expect(!job.mailbox.posted and job.mailbox.text == null);
    try invalid.object.put(a, "message", .{ .string = too_long[0..max_message_bytes] });
    try testSend(child, invalid, true);
    try testSend(child, note, false);
    try std.testing.expect(job.mailbox.text != null);
    // The reap path releases an unread note, and cleanup is idempotent.
    job.mailbox.deinit(job.ctx.gpa);
    try std.testing.expect(job.mailbox.text == null);
    job.mailbox.deinit(job.ctx.gpa);
}

test "worker events validate the entire id set before consuming anything" {
    var rig = TestRig.init();
    defer rig.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = testParent("family-a");
    var first = testJob(parent, 1);
    defer first.mailbox.deinit(first.ctx.gpa);
    var other = testJob(testParent("family-b"), 2);
    defer other.mailbox.deinit(other.ctx.gpa);
    try TestRig.add(&first);
    try TestRig.add(&other);
    const note = try testInput(a, "{\"to\":\"parent\",\"kind\":\"finding\",\"message\":\"do not lose me\"}");
    try testSend(testChild(parent, &first), note, true);
    const bad = [_][]const u8{
        "{\"mode\":\"next\",\"ids\":[1,2],\"wait_ms\":1}",
        "{\"mode\":\"next\",\"ids\":[1,99],\"wait_ms\":1}",
        "{\"mode\":\"next\",\"ids\":[1,1],\"wait_ms\":1}",
        "{\"mode\":\"next\",\"id\":1,\"ids\":[1],\"wait_ms\":1}",
        "{\"mode\":\"next\",\"ids\":[0],\"wait_ms\":1}",
        "{\"mode\":\"next\",\"ids\":[1],\"wait_ms\":0}",
        "{\"mode\":\"next\",\"ids\":[1,2,3,4,5,6,7,8,9],\"wait_ms\":1}",
    };
    for (bad) |text| {
        const output = try next(parent, try testInput(a, text));
        defer parent.gpa.free(output.text);
        try std.testing.expect(output.is_error);
    }
    var child = parent;
    child.from_sub = true;
    const good = try testInput(a, "{\"mode\":\"next\",\"ids\":[1],\"wait_ms\":1}");
    const denied = try next(child, good);
    defer parent.gpa.free(denied.text);
    try std.testing.expect(denied.is_error);
    try testTake(parent, good, 1, "finding", "do not lose me");
    try std.testing.expect(first.mailbox.text == null);
}

test "worker events are publication ordered, note before final, and failures replay" {
    var rig = TestRig.init();
    defer rig.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = testParent("family-a");
    var first = testJob(parent, 7);
    defer first.mailbox.deinit(first.ctx.gpa);
    var second = testJob(parent, 2);
    defer second.mailbox.deinit(second.ctx.gpa);
    const outside = testParent("family-b");
    var third = testJob(outside, 9);
    defer third.mailbox.deinit(third.ctx.gpa);
    try TestRig.add(&first);
    try TestRig.add(&second);
    try TestRig.add(&third);
    const n1 = try testInput(a, "{\"to\":\"parent\",\"kind\":\"finding\",\"message\":\"quote \\\" and \\\\ slash\"}");
    const n2 = try testInput(a, "{\"to\":\"parent\",\"kind\":\"blocker\",\"message\":\"second\"}");
    try testSend(testChild(parent, &first), n1, true);
    try testSend(testChild(outside, &third), n2, true);
    try testSend(testChild(parent, &second), n2, true);
    const outside_args = try testInput(a, "{\"mode\":\"next\",\"ids\":[9],\"wait_ms\":100}");
    try testTake(outside, outside_args, 9, "blocker", "second");
    testFinish(&second, true, "original failure");
    testFinish(&first, false, "");
    const args = try testInput(a, "{\"mode\":\"next\",\"ids\":[2,7],\"wait_ms\":100}");
    try testTake(parent, args, 7, "finding", "quote \" and \\ slash");
    try testTake(parent, args, 2, "blocker", "second");
    var empty: [0]u8 = .{};
    var fail_alloc = std.heap.FixedBufferAllocator.init(&empty);
    var no_memory = parent;
    no_memory.gpa = fail_alloc.allocator();
    try std.testing.expectError(error.OutOfMemory, next(no_memory, args));
    try std.testing.expect(!second.mailbox.final_read and !second.notified);
    try testTake(parent, args, 2, "failed", "original failure");
    try testTake(parent, args, 7, "completed", "");
    const all_read = try next(parent, args);
    defer parent.gpa.free(all_read.text);
    try std.testing.expect(std.mem.indexOf(u8, all_read.text, "no further events") != null);
    for (0..2) |_| {
        const replay = try subagent.agentOutput(parent.gpa, parent.io, 2, 0);
        defer parent.gpa.free(replay.text);
        try std.testing.expect(replay.is_error and std.mem.indexOf(u8, replay.text, "original failure") != null);
    }
}

test "worker events preserve ready notes across allocation failure, cancel and follow-up" {
    var rig = TestRig.init();
    defer rig.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = testParent("family-a");
    var job = testJob(parent, 1);
    defer job.mailbox.deinit(job.ctx.gpa);
    try TestRig.add(&job);
    const args = try testInput(a, "{\"mode\":\"next\",\"ids\":[1],\"wait_ms\":5}");
    const timeout = try next(parent, args);
    defer parent.gpa.free(timeout.text);
    try std.testing.expect(std.mem.indexOf(u8, timeout.text, "timeout") != null);
    const note = try testInput(a, "{\"to\":\"parent\",\"kind\":\"finding\",\"message\":\"kept\"}");
    try testSend(testChild(parent, &job), note, true);
    var empty: [0]u8 = .{};
    var fail_alloc = std.heap.FixedBufferAllocator.init(&empty);
    var no_memory = parent;
    no_memory.gpa = fail_alloc.allocator();
    try std.testing.expectError(error.OutOfMemory, next(no_memory, args));
    Agent.esc_cancel.store(true, .release);
    defer Agent.esc_cancel.store(false, .release);
    const interrupted = try next(parent, args);
    defer parent.gpa.free(interrupted.text);
    try std.testing.expect(interrupted.cancelled);
    Agent.esc_cancel.store(false, .release);
    @import("job_wait.zig").followup_pending.store(true, .release);
    defer @import("job_wait.zig").followup_pending.store(false, .release);
    const followup = try next(parent, args);
    defer parent.gpa.free(followup.text);
    try std.testing.expect(std.mem.indexOf(u8, followup.text, "interrupted") != null);
    @import("job_wait.zig").followup_pending.store(false, .release);
    try testTake(parent, args, 1, "finding", "kept");
}

test "worker events wake an already registered first-ready waiter" {
    var rig = TestRig.init();
    defer rig.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = testParent("family-a");
    var job = testJob(parent, 1);
    defer job.mailbox.deinit(job.ctx.gpa);
    try TestRig.add(&job);
    const args = try testInput(a, "{\"mode\":\"next\",\"ids\":[1],\"wait_ms\":5000}");
    const note = try testInput(a, "{\"to\":\"parent\",\"kind\":\"finding\",\"message\":\"ready\"}");
    var registered: Io.Event = .unset;
    var future = try parent.io.concurrent(nextImpl, .{ parent, args, &registered });
    var awaited = false;
    defer if (!awaited) {
        if (future.await(parent.io)) |out| parent.gpa.free(out.text) else |_| {}
    };
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(1000), .clock = .awake } };
    try registered.waitTimeout(parent.io, timeout);
    try testSend(testChild(parent, &job), note, true);
    const result = future.await(parent.io);
    awaited = true;
    const output = try result;
    defer parent.gpa.free(output.text);
    try std.testing.expect(std.mem.indexOf(u8, output.text, "ready") != null);
}

test "worker events serialize concurrent waiters and wake on completion" {
    var rig = TestRig.init();
    defer rig.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = testParent("family-a");
    var job = testJob(parent, 1);
    defer job.mailbox.deinit(job.ctx.gpa);
    try TestRig.add(&job);
    const args = try testInput(a, "{\"mode\":\"next\",\"ids\":[1],\"wait_ms\":5000}");
    const note = try testInput(a, "{\"to\":\"parent\",\"kind\":\"finding\",\"message\":\"note\"}");
    var ready_one: Io.Event = .unset;
    var ready_two: Io.Event = .unset;
    var one = try parent.io.concurrent(nextImpl, .{ parent, args, &ready_one });
    var joined_one = false;
    defer if (!joined_one) {
        if (one.await(parent.io)) |out| parent.gpa.free(out.text) else |_| {}
    };
    var two = try parent.io.concurrent(nextImpl, .{ parent, args, &ready_two });
    var joined_two = false;
    defer if (!joined_two) {
        if (two.await(parent.io)) |out| parent.gpa.free(out.text) else |_| {}
    };
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(1000), .clock = .awake } };
    try ready_one.waitTimeout(parent.io, timeout);
    try ready_two.waitTimeout(parent.io, timeout);
    try testSend(testChild(parent, &job), note, true);
    testFinish(&job, false, "final");
    const result_one = one.await(parent.io);
    joined_one = true;
    const out_one = try result_one;
    defer parent.gpa.free(out_one.text);
    const result_two = two.await(parent.io);
    joined_two = true;
    const out_two = try result_two;
    defer parent.gpa.free(out_two.text);
    const kind_one = (try testInput(a, out_one.text)).object.get("kind").?.string;
    const kind_two = (try testInput(a, out_two.text)).object.get("kind").?.string;
    try std.testing.expect((std.mem.eql(u8, kind_one, "finding") and std.mem.eql(u8, kind_two, "completed")) or
        (std.mem.eql(u8, kind_one, "completed") and std.mem.eql(u8, kind_two, "finding")));
    try std.testing.expect(job.mailbox.text == null and job.mailbox.final_read);
}
