//! Subagent activity on ACP. By default (mode `progress`) a child's work is
//! shown as standard `tool_call_update`s on its parent's tool call
//! (acp_subagent_progress.zig). The draft child-session stream (mode `draft`)
//! is used only when the client negotiated `subagents` and graff runs with
//! GRAFF_ACP_DRAFT_SUBAGENTS=1. Either way a child is exposed only while its
//! parent prompt is active.
const std = @import("std");
const Io = std.Io;
const main = @import("main.zig");
const sink = @import("engine_sink.zig");
const stream = @import("acp_stream.zig");
const proto = @import("acp_protocol.zig");
const util = @import("util.zig");
const progress = @import("acp_subagent_progress.zig");
const Why = @import("subagent_reason.zig").Why;

pub const Mode = enum { draft, progress };

pub const State = struct {
    out: *Io.Writer,
    parent: []const u8,
    output_lock: *Io.Mutex,
    mode: Mode = .draft,
};

var active: ?*State = null;

/// Connection-owned extension state. Unlike `active`, this survives parent
/// prompt boundaries so detached workers can keep reporting their progress.
pub const BackgroundState = struct {
    out: *Io.Writer,
    output_lock: *Io.Mutex,
    parent: []const u8 = "",
    enabled: bool = false,
    generation: u64 = 0,
};

var background: ?*BackgroundState = null;
var next_background_generation: u64 = 0;

/// Owned by the detached child, rather than the mutable ACP dispatch session.
pub const BackgroundHandle = struct {
    parent: []const u8,
    generation: u64,
    parent_call_id: []const u8,
};

pub fn installBackground(io: Io, state: *BackgroundState) void {
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    next_background_generation +%= 1;
    state.generation = next_background_generation;
    background = state;
}

/// Detach before the ACP transport is destroyed. Child jobs can still finish
/// during the parent process's final reap, but must not write to a dead pipe.
pub fn uninstallBackground(io: Io) void {
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    background = null;
}

pub fn configureBackground(io: Io, parent: []const u8, enabled: bool) void {
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    const state = background orelse return;
    state.parent = parent;
    state.enabled = enabled;
}

fn backgroundSendLocked(io: Io, handle: BackgroundHandle, id: []const u8, seq: u64, event: anytype) bool {
    const state = background orelse return false;
    if (state.generation != handle.generation or @import("acp_v2.zig").on()) return false;
    state.output_lock.lockUncancelable(io);
    defer state.output_lock.unlock(io);
    proto.writeNotification(state.out, "graff/subagent_event", .{
        .parentSessionId = handle.parent,
        .subagentSessionId = id,
        .parentToolCallId = handle.parent_call_id,
        .seq = seq,
        .event = event,
    }) catch return false;
    state.out.flush() catch {};
    return true;
}

fn backgroundSend(io: Io, handle: BackgroundHandle, id: []const u8, seq: u64, event: anytype) bool {
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    return backgroundSendLocked(io, handle, id, seq, event);
}

pub fn announceBackground(a: std.mem.Allocator, io: Io, id: []const u8, name: []const u8, task: []const u8, parent_call_id: []const u8, provider: []const u8, model: []const u8) ?BackgroundHandle {
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    const state = background orelse return null;
    if (!state.enabled or state.parent.len == 0) return null;
    const handle: BackgroundHandle = .{
        .parent = a.dupe(u8, state.parent) catch return null,
        .generation = state.generation,
        .parent_call_id = parent_call_id,
    };
    var title: [768]u8 = undefined;
    if (!backgroundSendLocked(io, handle, id, 0, .{
        .type = "spawn",
        .name = progress.displayName(&title, name, model),
        .task = util.utf8Prefix(task, 2048),
        .provider = provider,
        .model = model,
    })) return null;
    return handle;
}

/// The background `terminal` event. A failed or cancelled child adds
/// `reason`/`failureKind` beside `state` (ADR 0358); a completed one does not.
const Terminal = struct {
    state: []const u8,
    why: ?Why,

    pub fn jsonStringify(self: Terminal, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("terminal");
        try jw.objectField("state");
        try jw.write(self.state);
        if (self.why) |why| try why.writeFields(jw);
        try jw.endObject();
    }
};

pub fn finishBackground(io: Io, handle: BackgroundHandle, id: []const u8, seq: u64, outcome: []const u8, why: ?Why) void {
    _ = backgroundSend(io, handle, id, seq, Terminal{ .state = outcome, .why = why });
}

pub fn eligible(kind: []const u8, depth: u8, detached: bool) bool {
    return depth == 0 and !detached and std.mem.eql(u8, kind, "subagent");
}

pub fn install(io: Io, state: *State) void {
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    active = state;
    if (background) |bg| {
        if (bg.parent.len == 0) bg.parent = state.parent;
    }
}

pub fn uninstall(io: Io) void {
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    active = null;
}

pub fn announce(io: Io, id: []const u8, name: []const u8, task: []const u8, parent_call_id: []const u8, provider: []const u8, model: []const u8) bool {
    if (@import("acp_v2.zig").on()) return false;
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    const state = active orelse return false;
    if (state.mode != .draft) return false;
    state.output_lock.lockUncancelable(io);
    defer state.output_lock.unlock(io);
    var title: [768]u8 = undefined;
    proto.writeNotification(state.out, "session/update", .{ .sessionId = state.parent, .update = .{
        .sessionUpdate = "subagent_update",
        .subagentSessionId = id,
        .name = progress.displayName(&title, name, model),
        .task = util.utf8Prefix(task, 2048),
        ._meta = .{ .@"graff/parentToolCallId" = parent_call_id, .@"graff/subagent" = .{ .name = name, .provider = provider, .model = model } },
    } }) catch return false;
    state.out.flush() catch {};
    return true;
}

/// Whether this child should stream standard progress onto its parent's tool
/// call: a top-level `subagent` with a known parent call, in a prompt whose
/// client did not choose the draft child-session stream.
pub fn progressFor(io: Io, kind: []const u8, depth: u8, parent_call_id: []const u8) bool {
    // The v2 registry owns routing even if an association could not be made.
    if (@import("acp_v2.zig").on()) return false;
    if (depth != 0 or parent_call_id.len == 0 or !std.mem.eql(u8, kind, "subagent")) return false;
    if (!progress.enabled()) return false;
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    if (active) |state| return state.mode == .progress;
    if (background) |bg| return bg.parent.len > 0;
    return false;
}

/// The draft terminal frame's `_meta`. A failed or cancelled child adds
/// `graff/subagent` = `{reason, failureKind}` (ADR 0358).
const FinishMeta = struct {
    parent_call_id: []const u8,
    why: ?Why,

    pub fn jsonStringify(self: FinishMeta, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("graff/parentToolCallId");
        try jw.write(self.parent_call_id);
        if (self.why) |why| {
            try jw.objectField("graff/subagent");
            try jw.beginObject();
            try why.writeFields(jw);
            try jw.endObject();
        }
        try jw.endObject();
    }
};

pub fn finish(io: Io, id: []const u8, outcome: []const u8, why: ?Why, parent_call_id: []const u8) void {
    if (@import("acp_v2.zig").on()) return;
    main.g_gui_mu.lockUncancelable(io);
    defer main.g_gui_mu.unlock(io);
    const state = active orelse return;
    state.output_lock.lockUncancelable(io);
    defer state.output_lock.unlock(io);
    proto.writeNotification(state.out, "session/update", .{ .sessionId = state.parent, .update = .{
        .sessionUpdate = "subagent_update",
        .subagentSessionId = id,
        .state = outcome,
        ._meta = FinishMeta{ .parent_call_id = parent_call_id, .why = why },
    } }) catch return;
    state.out.flush() catch {};
}

/// Fan out the child's semantic events to its own ACP session, retaining the
/// existing recorder sink for graff/agents inspection and terminal frontends.
pub const ChildSink = struct {
    id: []const u8,
    io: Io,
    recorder: ?sink.EngineSink = null,
    v2_handle: ?@import("acp_v2_activity.zig").Handle = null,
    child_stream: @import("acp_child_stream.zig").Stream = .{},
    background_handle: ?BackgroundHandle = null,
    seq: u64 = 1,
    progress: ?progress.Progress = null,

    pub fn engineSink(self: *ChildSink) sink.EngineSink {
        return .{ .ctx = self, .vt = &vtable };
    }

    const vtable: sink.VTable = .{ .emit = emit, .durable = false };

    fn emit(ctx: *anyopaque, stamped: sink.Stamped) void {
        const self: *ChildSink = @ptrCast(@alignCast(ctx));
        if (self.recorder) |record| record.vt.emit(record.ctx, stamped);
        if (self.v2_handle) |handle| {
            @import("acp_v2_activity.zig").childEvent(self.io, handle, &self.child_stream, stamped, @import("acp_child_stream.zig").Stream.emit);
            return;
        }
        if (@import("acp_v2.zig").on()) return;
        if (self.background_handle) |handle| {
            self.emitBackground(stamped, handle);
            return;
        }
        if (self.progress != null) {
            self.emitProgress(stamped);
            return;
        }
        main.g_gui_mu.lockUncancelable(self.io);
        defer main.g_gui_mu.unlock(self.io);
        const state = active orelse return;
        state.output_lock.lockUncancelable(self.io);
        defer state.output_lock.unlock(self.io);
        const w = state.out;
        switch (stamped.event) {
            .reasoning_delta => |v| stream.writeThought(w, self.id, v.text) catch return,
            .text_delta => |v| stream.writeMessage(w, self.id, v.text) catch return,
            .tool_call_announced => |v| {
                if (v.ask_user or std.mem.eql(u8, v.name, "attempt_completion")) return;
                stream.writeToolCall(w, self.id, v.id, v.name, v.input) catch return;
            },
            .tool_result => |v| {
                if (v.ask_user or std.mem.eql(u8, v.name, "attempt_completion")) return;
                stream.writeToolDone(w, self.id, v.id, v.is_error or v.cancelled, v.text, v.run_task) catch return;
            },
            .tool_rejected => |v| stream.writeToolDone(w, self.id, v.id, true, v.message, null) catch return,
            else => return,
        }
        w.flush() catch {};
    }

    fn emitProgress(self: *ChildSink, stamped: sink.Stamped) void {
        const p = &self.progress.?;
        const tool_event = switch (stamped.event) {
            .text_delta => |v| blk: {
                p.addText(v.text);
                break :blk false;
            },
            .tool_call_announced => |v| blk: {
                if (v.ask_user or std.mem.eql(u8, v.name, "attempt_completion")) return;
                p.toolLine(v.name, v.input);
                break :blk true;
            },
            .tool_result => |v| blk: {
                if (!(v.is_error or v.cancelled)) return;
                var b: [progress.line_max]u8 = undefined;
                p.addLine(std.fmt.bufPrint(&b, "✗ {s} failed", .{v.name}) catch "✗ failed");
                break :blk true;
            },
            .tool_rejected => blk: {
                p.addLine("✗ tool call rejected");
                break :blk true;
            },
            else => return,
        };
        if (!p.due(util.unixMs(self.io), tool_event)) return;
        self.publishProgress("running", null);
    }

    fn publishProgress(self: *ChildSink, state_label: []const u8, why: ?Why) void {
        if (@import("acp_v2.zig").on()) return;
        const p = &(self.progress orelse return);
        main.g_gui_mu.lockUncancelable(self.io);
        defer main.g_gui_mu.unlock(self.io);
        if (active) |state| {
            state.output_lock.lockUncancelable(self.io);
            defer state.output_lock.unlock(self.io);
            progress.write(state.out, state.parent, p, state_label, why) catch return;
            state.out.flush() catch {};
            return;
        }
        if (background) |bg| {
            if (bg.parent.len == 0) return;
            bg.output_lock.lockUncancelable(self.io);
            defer bg.output_lock.unlock(self.io);
            progress.write(bg.out, bg.parent, p, state_label, why) catch return;
            bg.out.flush() catch {};
        }
    }

    /// Publish identity before the first text/tool event (reasoning can take time).
    pub fn startProgress(self: *ChildSink) void {
        if (self.progress) |*p| p.started_ms = util.unixMs(self.io);
        self.publishProgress("running", null);
    }

    /// The child's last word on its parent's tool call. The parent's own tool
    /// result, when it has one, follows and replaces this. `why` says why a
    /// failed or cancelled child ended (ADR 0358); a detached child has no
    /// parent result, so for it this is the only cause the client gets.
    pub fn finishProgress(self: *ChildSink, outcome: []const u8, why: ?Why) void {
        const p = &(self.progress orelse return);
        p.addLine(if (std.mem.eql(u8, outcome, "completed")) "✓ finished" else if (std.mem.eql(u8, outcome, "cancelled")) "■ cancelled" else "✗ failed");
        self.publishProgress(outcome, why);
    }

    fn emitBackground(self: *ChildSink, stamped: sink.Stamped, handle: BackgroundHandle) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var bytes: Io.Writer.Allocating = .init(a);
        defer bytes.deinit();
        const w = &bytes.writer;
        switch (stamped.event) {
            .reasoning_delta => |v| stream.writeThought(w, self.id, v.text) catch return,
            .text_delta => |v| stream.writeMessage(w, self.id, v.text) catch return,
            .tool_call_announced => |v| {
                if (v.ask_user or std.mem.eql(u8, v.name, "attempt_completion")) return;
                stream.writeToolCall(w, self.id, v.id, v.name, v.input) catch return;
            },
            .tool_result => |v| {
                if (v.ask_user or std.mem.eql(u8, v.name, "attempt_completion")) return;
                stream.writeToolDone(w, self.id, v.id, v.is_error or v.cancelled, v.text, v.run_task) catch return;
            },
            .tool_rejected => |v| stream.writeToolDone(w, self.id, v.id, true, v.message, null) catch return,
            else => return,
        }
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, w.buffered(), .{}) catch return;
        const params = parsed.object.get("params") orelse return;
        if (params != .object) return;
        const update = params.object.get("update") orelse return;
        if (backgroundSend(self.io, handle, self.id, self.seq, .{ .type = "update", .update = update }))
            self.seq += 1;
    }
};

test "negotiated child stream announces before activity and terminates on parent" {
    var buffer: [8192]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    const io = std.testing.io;
    var output_lock: Io.Mutex = .init;
    var state: State = .{ .out = &out, .parent = "parent", .output_lock = &output_lock };
    install(io, &state);
    defer uninstall(io);
    try std.testing.expect(announce(io, "child", "Scout", "Inspect the code", "spawn-1", "fixture", "reader-model"));
    var child: ChildSink = .{ .id = "child", .io = io };
    const emit_sink = child.engineSink();
    emit_sink.emit(io, .{ .reasoning_delta = .{ .text = "I will inspect it" } });
    emit_sink.emit(io, .{ .tool_call_announced = .{ .id = "read-1", .name = "read_file", .input = .null } });
    emit_sink.emit(io, .{ .tool_result = .{ .id = "read-1", .name = "read_file", .text = "contents", .is_error = false } });
    emit_sink.emit(io, .{ .text_delta = .{ .text = "Found the cause" } });
    finish(io, "child", "completed", null, "spawn-1");
    const wire = out.buffered();
    const announced = std.mem.indexOf(u8, wire, "\"subagentSessionId\":\"child\"") orelse return error.MissingAnnouncement;
    const thought = std.mem.indexOf(u8, wire, "agent_thought_chunk") orelse return error.MissingThought;
    const call = std.mem.indexOf(u8, wire, "\"toolCallId\":\"read-1\"") orelse return error.MissingTool;
    const answer = std.mem.indexOf(u8, wire, "Found the cause") orelse return error.MissingAnswer;
    const terminal = std.mem.indexOf(u8, wire, "\"state\":\"completed\"") orelse return error.MissingTerminal;
    try std.testing.expect(announced < thought and thought < call and call < answer and answer < terminal);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"sessionId\":\"child\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"graff/parentToolCallId\":\"spawn-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"name\":\"Scout · reader-model\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"model\":\"reader-model\"") != null);
}

test "draft child sessions exclude detached and nested workers" {
    try std.testing.expect(eligible("subagent", 0, false));
    try std.testing.expect(!eligible("subagent", 0, true));
    try std.testing.expect(!eligible("subagent", 1, false));
    try std.testing.expect(!eligible("workflow_task", 0, false));
}

test "default progress mode streams the child's work onto the parent tool call" {
    var buffer: [16384]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    const io = std.testing.io;
    var output_lock: Io.Mutex = .init;
    var state: State = .{ .out = &out, .parent = "parent", .output_lock = &output_lock, .mode = .progress };
    install(io, &state);
    defer uninstall(io);
    // The draft announcement is not used in progress mode.
    try std.testing.expect(!announce(io, "child", "Scout", "Inspect", "spawn-1", "fixture", "reader-model"));
    try std.testing.expect(progressFor(io, "subagent", 0, "spawn-1"));
    try std.testing.expect(!progressFor(io, "subagent", 1, "spawn-1"));
    try std.testing.expect(!progressFor(io, "subagent", 0, ""));
    var child: ChildSink = .{ .id = "child", .io = io, .progress = .{ .parent_call_id = "spawn-1", .child_id = "child", .name = "Scout", .provider = "fixture", .model = "reader-model" } };
    child.startProgress();
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"title\":\"Scout · reader-model\"") != null);
    const emit_sink = child.engineSink();
    var input: std.json.ObjectMap = .empty;
    defer input.deinit(std.testing.allocator);
    try input.put(std.testing.allocator, "path", .{ .string = "src/main.zig" });
    emit_sink.emit(io, .{ .tool_call_announced = .{ .id = "read-1", .name = "read_file", .input = .{ .object = input } } });
    emit_sink.emit(io, .{ .tool_result = .{ .id = "read-1", .name = "bash", .text = "boom", .is_error = true } });
    child.finishProgress("completed", null);
    const wire = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"sessionUpdate\":\"tool_call_update\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"toolCallId\":\"spawn-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "read_file: src/main.zig") != null);
    // Two running updates, one call (the failed result is not another
    // call). No metrics on the identity or terminal frames.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wire, "\"toolCalls\":1"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wire, "\"elapsedMs\":"));
    try std.testing.expect(std.mem.indexOf(u8, wire, "bash failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"sessionId\":\"parent\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"model\":\"reader-model\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"provider\":\"fixture\"") != null);
    // No child session, no draft updates, and no status flip on the parent call.
    try std.testing.expect(std.mem.indexOf(u8, wire, "subagent_update") == null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"status\"") == null);
}

test "detached child continues streaming progress across turn boundaries via BackgroundState" {
    var buffer: [16384]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    const io = std.testing.io;
    var output_lock: Io.Mutex = .init;
    var bg: BackgroundState = .{ .out = &out, .output_lock = &output_lock, .parent = "parent-sess" };
    installBackground(io, &bg);
    defer uninstallBackground(io);

    // Parent prompt is not active (already returned end_turn), yet progressFor stays enabled.
    try std.testing.expect(progressFor(io, "subagent", 0, "bg-call-1"));
    var child: ChildSink = .{ .id = "sa-001-bg", .io = io, .progress = .{ .parent_call_id = "bg-call-1", .child_id = "sa-001-bg", .name = "Worker", .provider = "fixture", .model = "reader-model" } };
    child.startProgress();
    child.finishProgress("completed", null);
    const wire = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"sessionId\":\"parent-sess\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"toolCallId\":\"bg-call-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"state\":\"completed\"") != null);
}

fn enableV2ForWorkerTest() !void {
    const v2 = @import("acp_v2.zig");
    v2.gate = true;
    var params: std.json.ObjectMap = .empty;
    defer params.deinit(std.testing.allocator);
    try params.put(std.testing.allocator, "protocolVersion", .{ .integer = 2 });
    v2.negotiate(.{ .object = params }, 1);
}

fn disableV2ForWorkerTest() void {
    const v2 = @import("acp_v2.zig");
    v2.negotiate(null, 0);
    v2.gate = null;
}

fn workerTestCtx(budget: ?*@import("run_budget.zig").RunBudget) @import("tools.zig").ToolCtx {
    return .{ .gpa = std.testing.allocator, .io = std.testing.io, .client = undefined, .provider = undefined, .parent_tool_call_id = "call-1", .from_sub = false, .registry = null, .tracer = null, .approvals = null, .run_budget = budget };
}

test "v2 worker preflight failure terminates once without legacy progress" {
    const cancelled = @import("agent.zig").Agent.esc_cancel.swap(false, .acq_rel);
    defer @import("agent.zig").Agent.esc_cancel.store(cancelled, .release);
    try enableV2ForWorkerTest();
    defer disableV2ForWorkerTest();
    const io = std.testing.io;
    const activity = @import("acp_v2_activity.zig");
    var output_lock: Io.Mutex = .init;
    var bytes: [16384]u8 = undefined;
    var out: Io.Writer = .fixed(&bytes);
    activity.install(io, &out, &output_lock);
    defer activity.uninstall(io);
    activity.attach(io, "parent");
    try std.testing.expect(!progressFor(io, "subagent", 0, "call-1"));
    var budget: @import("run_budget.zig").RunBudget = .{ .max_depth = 0 };
    const run = try @import("subagent_run.zig").runSub(workerTestCtx(&budget), "subagent", "Scout", "Inspect", null, "", .shared_cwd, false, null, null);
    defer std.testing.allocator.free(run.output.text);
    try std.testing.expect(run.output.is_error);
    const wire = out.buffered();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wire, "\"sessionUpdate\":\"subagent_update\""));
    try std.testing.expect(std.mem.indexOf(u8, wire, "agent depth limit reached") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"stopReason\":\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "graff/subagent_event") == null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "tool_call_update") == null);
}

test "v2 queued cancellation retires once and never consumes an admission slot" {
    try enableV2ForWorkerTest();
    defer disableV2ForWorkerTest();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const activity = @import("acp_v2_activity.zig");
    const sub = @import("subagent.zig");
    var output_lock: Io.Mutex = .init;
    var bytes: [16384]u8 = undefined;
    var out: Io.Writer = .fixed(&bytes);
    activity.install(io, &out, &output_lock);
    defer activity.uninstall(io);
    activity.attach(io, "parent");
    const saved = sub.g_agent_jobs;
    sub.g_agent_jobs = .{};
    defer {
        sub.g_agent_jobs.list.deinit(gpa);
        sub.g_agent_jobs = saved;
    }
    var label = [_]u8{'x'};
    var job: sub.AgentJob = .{ .id = 91, .label = &label, .prompt = &label, .niche = &label, .isolation = .shared_cwd, .isolation_fallback = false, .ctx = workerTestCtx(null) };
    defer job.feedback.deinit(gpa);
    defer gpa.free(job.result);
    job.feedback.setSubId(1, "child-queued");
    job.feedback.acp_child = activity.announceChild(io, "child-queued", "Scout", "Inspect", "call-1", null, true) orelse return error.MissingChild;
    try sub.g_agent_jobs.list.append(gpa, &job);
    // Another root must not be able to cancel this owner's child.
    activity.attach(io, "other");
    try std.testing.expect(!activity.cancelChild(io, "child-queued"));
    activity.attach(io, "parent");
    try std.testing.expect(activity.cancelChild(io, "child-queued"));
    try std.testing.expect(@import("subagent_acp_job.zig").cancelQueued(io, "child-queued"));
    try std.testing.expect(!@import("subagent_acp_job.zig").cancelQueued(io, "child-queued"));
    try std.testing.expect(job.done and job.is_error and !job.admitted);
    try std.testing.expect(job.feedback.acp_child != null); // immutable association for handoff provenance
    try std.testing.expectEqual(@as(u32, 0), sub.g_agent_jobs.active);
    try std.testing.expect(job.mailbox.final_seq != 0);
    try std.testing.expect(sub.admitOneLocked(&sub.g_agent_jobs) == null);
    const wire = out.buffered();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wire, "\"sessionUpdate\":\"subagent_update\""));
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"stopReason\":\"cancelled\"") != null);
    try std.testing.expect(std.mem.lastIndexOf(u8, wire, "\"background\":[]") != null);
}

test "v2 feedback is linked only after atomic history delivery" {
    try enableV2ForWorkerTest();
    defer disableV2ForWorkerTest();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const activity = @import("acp_v2_activity.zig");
    var output_lock: Io.Mutex = .init;
    var bytes: [16384]u8 = undefined;
    var out: Io.Writer = .fixed(&bytes);
    activity.install(io, &out, &output_lock);
    defer activity.uninstall(io);
    activity.attach(io, "parent");
    var inbox: @import("subagent_feedback.zig").Inbox = .{};
    defer inbox.deinit(gpa);
    inbox.acp_child = activity.announceChild(io, "child-feedback", "Scout", "Inspect", "call-1", null, true) orelse return error.MissingChild;
    try inbox.enqueue(gpa, io, "steer after enqueue");
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "session_message") == null);
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var failed_history: std.json.Array = .init(failing.allocator());
    defer failed_history.deinit();
    try std.testing.expectError(error.OutOfMemory, inbox.deliver(gpa, io, failing.allocator(), &failed_history));
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "session_message") == null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var history: std.json.Array = .init(arena.allocator());
    try std.testing.expect(try inbox.deliver(gpa, io, arena.allocator(), &history));
    try std.testing.expectEqual(@as(usize, 1), history.items.len);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.buffered(), "\"sessionUpdate\":\"session_message\""));
    try std.testing.expect(!try inbox.deliver(gpa, io, arena.allocator(), &history));
    activity.childFinish(io, inbox.acp_child.?, "completed", null);
}
