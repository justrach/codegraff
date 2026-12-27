//! External tool-batch execution: sequential when any mutating tool is in
//! the batch, otherwise the existing parallel fan-out. Esc after preflight
//! still writes an error result for every remaining call id so the model
//! never sees a dangling tool_use.
const std = @import("std");
const Io = std.Io;

const main_mod = @import("main.zig");
const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const tools_mod = @import("tools.zig");
const ToolCall = tools_mod.ToolCall;
const ExecResult = tools_mod.ExecResult;
const ToolCtx = tools_mod.ToolCtx;
const ToolOutput = tools_mod.ToolOutput;
const exec = @import("exec.zig");
const execTool = exec.execTool;
const imagegen = @import("imagegen.zig");
const terminal = @import("term.zig");
const tty = terminal.tty;
const engine_events = @import("engine_events.zig");
const engine_sink = @import("engine_sink.zig");
const tool_handle = @import("tool_handle.zig");
const eval_control = @import("agent_eval_control.zig");

pub const skipped_text = "tool execution skipped because the operation was aborted";

/// Write / edit / imagegen serialize the whole batch so a later edit cannot
/// race a write on the same path. Mixing bash with write/edit still
/// serializes, because write/edit do. Shell-only batches stay parallel
/// (#266); the parent joins all results before converting/freeing them (#1166).
pub fn isSequential(name: []const u8) bool {
    if (@import("python_repl.zig").isTool(name)) return true;
    if (std.mem.eql(u8, name, @import("jev_tool.zig").name)) return true;
    if (std.mem.eql(u8, name, "write_file")) return true;
    if (std.mem.eql(u8, name, "edit_file")) return true;
    if (std.mem.eql(u8, name, "rlm")) return true; // a script can contain edits
    if (std.mem.eql(u8, name, imagegen.tool_name)) return true;
    return false;
}

test "optional effort selections serialize in model call order" {
    try std.testing.expect(isSequential(@import("jev_tool.zig").name));
    try std.testing.expect(!isSequential("shell"));
}

const isShellName = @import("shell_tool.zig").runsCommand;

pub fn batchNeedsSerial(calls: []const ToolCall, ext_idx: []const usize) bool {
    for (ext_idx) |i| {
        if (isSequential(calls[i].name)) return true;
    }
    return false;
}

pub fn context(self: *Agent) ToolCtx {
    return .{
        .gpa = self.gpa,
        .io = self.io,
        .client = self.client,
        .provider = self.provider,
        .jev_effort_pending = &self.jev_effort_pending,
        .subagent_provider = self.subagent_provider,
        .subagent_cross_provider = self.subagent_cross_provider,
        .registry = self.registry,
        .image_sink = &self.tool_images,
        .nanocua_turn = self.nanocua_turn,
        .from_sub = self.sub,
        .worker_batch = @import("worker_policy.zig").eligible(self),
        .owner_collects = true,
        .interactive_children = !self.sub and @import("subagent_interactive.zig").enabled.load(.acquire),
        .session_name = self.session_name,
        .worker_family = self.worker_family orelse @import("http_headers.zig").sessionId(self.io),
        .worker_id = self.worker_id,
        .has_eval = self.eval_cmd != null,
        .approvals = self.approvals,
        .plan_read_owner = self,
        .tracer = self.tracer,
        .run_budget = self.run_budget,
        .host_gate = .{ .context = self, .check = @import("agent_tool_gate.zig").hostGate },
        .depth = self.depth,
        .snapshots = self.snapshots,
        .tools_used = &self.tools_used,
        .loop_deadline_ms = self.loop_deadline_ms,
        .agent_cwd = self.agent_cwd,
        .lsp_registry = self.lsp_registry,
        .hard_policy = @import("hard_policy_context.zig").captureAgent(self),
        .subagent_feedback = self.feedback,
        .subagent_changes = self.subagent_changes,
        .read_miss = &self.read_miss,
        .parent_effort = self.reasoning,
        .parent_messages = self.messages.items,
        .read_only_shell = self.read_only,
    };
}

pub fn runExternal(self: *Agent, calls: []const ToolCall, ext_idx: []const usize, results: []ExecResult) !void {
    if (ext_idx.len == 0) return;
    const serial = batchNeedsSerial(calls, ext_idx);
    if (ext_idx.len > 1 and !self.sub and !serial) {
        engine_sink.forAgent(self).emit(self.io, .{ .parallel_batch_started = .{ .count = ext_idx.len } });
    }
    const ctx = context(self);
    const esc_watch = !self.sub and self.in != null and main_mod.use_color and !main_mod.json_mode;
    var esc_tio: ?tty.RawState = null;
    var esc_fut: ?Io.Future(void) = null;
    if (esc_watch) if (Agent.rawNonblockStdin()) |tio| {
        esc_tio = tio;
        Agent.esc_watch_done.store(false, .release);
        // async may run inline on a busy pool. Only this caller can stop the
        // watcher, so never run it in place of the tools it is watching.
        esc_fut = self.io.concurrent(Agent.escWatchTask, .{}) catch null;
    };
    defer if (esc_tio) |tio| {
        Agent.esc_watch_done.store(true, .release);
        if (esc_fut) |*f| f.await(self.io);
        Agent.drainStdin();
        tty.restore(tio);
    };

    try @import("subagent_schedule.zig").run(self, ctx, calls, ext_idx, results, serial, runSerial, runParallel, runReady);

    if (ext_idx.len > 1 and !self.sub and !serial) {
        var tally: engine_events.BatchOutcome = .{ .done = 0, .failed = 0, .cancelled = 0 };
        for (ext_idx) |i| {
            const r = results[i];
            if (r.cancelled) tally.cancelled += 1 else if (r.is_error) tally.failed += 1 else tally.done += 1;
        }
        engine_sink.forAgent(self).emit(self.io, .{ .parallel_batch_finished = tally });
    }
}

fn skipResult(self: *Agent, call: ToolCall) ExecResult {
    engine_sink.forAgent(self).emit(self.io, .{ .tool_rejected = .{
        .id = call.id,
        .name = call.name,
        .input = call.input,
        .reason = "aborted",
        .message = skipped_text,
    } });
    return .{ .text = skipped_text, .is_error = true, .cancelled = true, .not_started = true };
}

pub fn takeOutput(self: *Agent, call: ToolCall, output: ToolOutput, handle_threshold: usize, handle_target: tool_handle.Target) !ExecResult {
    if (!self.sub) if (output.pending_shell_job_id) |jid| self.pending_turn_shell_jobs.add(jid);
    self.read_miss.noteOutput(call.name, call.input, output.text, output.is_error);
    if (!self.sub and std.mem.eql(u8, call.name, "rlm"))
        @import("rlm_read_lesson.zig").observe(self, output);
    // Only the owner publishes the newly useful continuation schema, after the
    // batch joins. Ephemeral spawns leave the catalog's stable prefix alone.
    const fold = @import("native_fold.zig");
    if (!self.sub and !self.read_only and !main_mod.plan_mode and !output.is_error and
        std.mem.eql(u8, call.name, "subagent") and @import("json_args.zig").flag(call.input, "retained") and
        fold.isFolded("subagent_resume") and !fold.isLoaded("subagent_resume"))
    {
        const a = self.scratchAlloc();
        if (@import("hard_policy_context.zig").checkAgent(self, a, "tool.use", "subagent_resume") == null and
            (@import("native_fold_load.zig").canLoadFoldedSpec(a, "subagent_resume") catch null) != null)
            fold.markIfFolded("subagent_resume");
    }
    const reflect = @import("playbook_reflect.zig");
    if (isShellName(call.name)) {
        if (output.is_error) {
            reflect.noteFailure(output.text);
        } else if (reflect.editedAfterFailure()) {
            reflect.afterShellRecovery(self, "shell verification passed after edit", output.text);
        }
    } else if (!output.is_error and (std.mem.eql(u8, call.name, "edit_file") or std.mem.eql(u8, call.name, "write_file"))) {
        reflect.noteEditAfterFailure();
    }
    const msg_alloc = self.historyAlloc();
    const locations = @import("worker_read_locations.zig");
    const indexed = self.sub and !output.is_error and locations.eligible(call);
    // The Responses wire would spill these again at 16 KiB, after losing the
    // original tool name. Apply its real ceiling here for indexable reads.
    const limit = if ((indexed or call.read_focus != null) and self.provider.kind == .responses) @min(handle_threshold, @import("messages.zig").responses_output_cap) else handle_threshold;
    const handled = try tool_handle.forResult(self.gpa, msg_alloc, handle_target, output.text, limit);
    const preview = try tool_handle.withFirstNote(msg_alloc, handled, &self.handle_note_shown);
    const indexed_preview = if (indexed and handled.path != null) locations.appendFor(msg_alloc, preview, output.text, limit, call.read_focus != null) else preview;
    const focused = if (call.read_focus) |question| (if (!output.is_error and handled.path != null)
        @import("worker_read_focus.zig").excerpts(msg_alloc, output.text, question, @min(8192, limit -| indexed_preview.len -| 1))
    else
        null) else null;
    const text = if (focused) |windows| try std.mem.concat(msg_alloc, u8, &.{ indexed_preview, "\n", windows }) else indexed_preview;
    @import("context_savings.zig").noteHandle(handled.bytes, text.len);
    if (self.eval_cmd != null and eval_control.toolInvalidatesEval(call)) {
        self.eval_verified = false;
        self.eval_repair_pending = false;
    }
    @import("operation_journal.zig").delivered(self.io, output.journal_op);
    return .{ .text = text, .is_error = output.is_error, .not_started = output.not_started, .cancelled = output.cancelled, .pending = output.pending, .ms = output.ms, .run_task = output.run_task };
}

pub fn handleTarget(self: *Agent) tool_handle.Target {
    return .{
        .io = self.io,
        .dir = .cwd(),
        .run_id = if (self.tracer) |tr| tr.identity.run_id else "untraced",
    };
}

fn runSerial(self: *Agent, ctx: ToolCtx, calls: []const ToolCall, ext_idx: []const usize, results: []ExecResult) !void {
    const handle_threshold = tool_handle.effectiveThreshold(self.provider.perOutputCap());
    const handle_tgt = handleTarget(self);
    for (ext_idx) |i| {
        if (!self.sub) @import("live_control.zig").boundary(self.io);
        if (@import("agent_interrupt.zig").foregroundInterrupted(self)) {
            results[i] = skipResult(self, calls[i]);
            continue;
        }
        const output = execTool(at(ctx, i), calls[i]);
        defer self.gpa.free(output.text);
        results[i] = try takeOutput(self, calls[i], output, handle_threshold, handle_tgt);
    }
}

/// `ctx` for the call at position `i` of the batch (#1866).
fn at(ctx: ToolCtx, i: usize) ToolCtx {
    var positioned = ctx;
    positioned.call_seq = @intCast(i);
    return positioned;
}

const Completions = Io.Queue(usize);

fn runAndNotify(ctx: ToolCtx, call: ToolCall, done: *Completions, k: usize) ToolOutput {
    defer done.putOneUncancelable(ctx.io, k) catch unreachable;
    return execTool(ctx, call);
}

/// A notification selects which future to join, never a borrowed output.
/// Allocate before launching: no fallible exit until every future is joined,
/// even if the run is interrupted or the pool falls back to inline execution.
fn runReady(self: *Agent, ctx: ToolCtx, calls: []const ToolCall, ext_idx: []const usize, results: []ExecResult, ready: *@import("subagent_schedule.zig").Ready) !void {
    const futures = try self.gpa.alloc(Io.Future(ToolOutput), ext_idx.len);
    defer self.gpa.free(futures);
    const outputs = try self.gpa.alloc(?ToolOutput, ext_idx.len);
    defer self.gpa.free(outputs);
    @memset(outputs, null);
    // One slot per possible outstanding send, including an inline fallback.
    var storage: [@import("subagent_spawn.zig").max_live]usize = undefined;
    var done: Completions = .init(&storage);
    while (true) {
        while (ready.next(self, calls, results)) |k| {
            const i = ext_idx[k];
            const args = .{ at(ctx, i), calls[i], &done, k };
            futures[k] = self.io.concurrent(runAndNotify, args) catch self.io.async(runAndNotify, args);
        }
        if (ready.running == 0) break;
        const k = done.getOneUncancelable(self.io) catch unreachable;
        const output = futures[k].await(self.io);
        outputs[k] = output;
        ready.finish(k, output);
    }
    // As in runParallel, only the owner converts, publishes and frees results,
    // in source order and after the final join (#1166).
    defer for (outputs) |slot| if (slot) |output| self.gpa.free(output.text);
    const threshold = tool_handle.effectiveThreshold(self.provider.perOutputCap());
    const target = handleTarget(self);
    for (ext_idx, outputs) |i, slot| {
        const output = slot orelse continue;
        results[i] = try takeOutput(self, calls[i], output, threshold, target);
    }
}

fn runParallel(self: *Agent, ctx: ToolCtx, calls: []const ToolCall, ext_idx: []const usize, results: []ExecResult) !void {
    var spawn_at: std.ArrayList(usize) = .empty;
    defer spawn_at.deinit(self.gpa);
    for (ext_idx) |i| {
        if (!self.sub) @import("live_control.zig").boundary(self.io);
        if (@import("agent_interrupt.zig").foregroundInterrupted(self)) {
            results[i] = skipResult(self, calls[i]);
            continue;
        }
        try spawn_at.append(self.gpa, i);
    }
    if (spawn_at.items.len == 0) return;

    const futures = try self.gpa.alloc(Io.Future(ToolOutput), spawn_at.items.len);
    defer self.gpa.free(futures);
    const outputs = try self.gpa.alloc(ToolOutput, spawn_at.items.len);
    defer self.gpa.free(outputs);
    for (spawn_at.items, futures, 0..) |i, *fut, k| {
        // The progress and Esc watchers can exhaust the async pool. A shell
        // running inline would then block dispatch of its siblings (#266).
        // Only the last shell can safely run inline. Keep the join barrier
        // below: no result is converted or freed while a sibling runs (#1166).
        const args = .{ at(ctx, i), calls[i] };
        fut.* = if (k + 1 == futures.len and isShellName(calls[i].name))
            self.io.async(execTool, args)
        else
            self.io.concurrent(execTool, args) catch self.io.async(execTool, args);
    }
    for (futures, outputs) |*fut, *output| output.* = fut.await(self.io);
    defer for (outputs) |output| self.gpa.free(output.text);

    const handle_threshold = tool_handle.effectiveThreshold(self.provider.perOutputCap());
    const handle_tgt = handleTarget(self);
    for (spawn_at.items, outputs) |i, output| {
        results[i] = try takeOutput(self, calls[i], output, handle_threshold, handle_tgt);
    }
}

test "isSequential: mutating file tools, not shell or reads" {
    try std.testing.expect(isSequential("write_file"));
    try std.testing.expect(isSequential("edit_file"));
    try std.testing.expect(isSequential(imagegen.tool_name));
    try std.testing.expect(!isSequential("shell"));
    try std.testing.expect(!isSequential("bash"));
    try std.testing.expect(!isSequential("read_file"));
    try std.testing.expect(!isSequential("codedb"));
    try std.testing.expect(!isSequential("webfetch"));
    try std.testing.expect(!isSequential("subagent"));
}

test "batchNeedsSerial: file mutations serialize; bash-only stays parallel" {
    const read = ToolCall{ .id = "1", .name = "read_file", .input = .{ .object = .empty } };
    const write = ToolCall{ .id = "2", .name = "write_file", .input = .{ .object = .empty } };
    const codedb = ToolCall{ .id = "3", .name = "codedb", .input = .{ .object = .empty } };
    const bash = ToolCall{ .id = "4", .name = "bash", .input = .{ .object = .empty } };
    const mixed = [_]ToolCall{ read, write };
    try std.testing.expect(batchNeedsSerial(&mixed, &.{ 0, 1 }));
    const reads = [_]ToolCall{ read, codedb };
    try std.testing.expect(!batchNeedsSerial(&reads, &.{ 0, 1 }));
    const only_write = [_]ToolCall{write};
    try std.testing.expect(batchNeedsSerial(&only_write, &.{0}));
    const two_bash = [_]ToolCall{ bash, bash };
    try std.testing.expect(!batchNeedsSerial(&two_bash, &.{ 0, 1 }));
    const bash_write = [_]ToolCall{ bash, write };
    try std.testing.expect(batchNeedsSerial(&bash_write, &.{ 0, 1 }));
}

test "isShellName: bash and shell, not reads" {
    try std.testing.expect(isShellName("bash"));
    try std.testing.expect(isShellName("shell"));
    try std.testing.expect(!isShellName("read_file"));
    try std.testing.expect(!isShellName("webfetch"));
}

test "skipped_text is a stable model-facing sentence" {
    try std.testing.expect(std.mem.indexOf(u8, skipped_text, "skipped") != null);
    try std.testing.expect(std.mem.indexOf(u8, skipped_text, "aborted") != null);
}
