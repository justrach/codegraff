const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const agent_mod = @import("agent.zig");
const provider_mod = @import("provider.zig");
const main_mod = @import("main.zig");
const providers = @import("providers.zig");
const telemetry = @import("telemetry.zig");
const session = @import("session.zig");
const stream = @import("acp_stream.zig");
const review = @import("review.zig");
const messages = @import("messages.zig");
const cancel_source = @import("cancel_source.zig");
const trace = @import("trace.zig");
const turn_trace = @import("mainloop_trace.zig");
const proto = @import("acp_protocol.zig");
const followups = @import("followups.zig");
const steer_now = @import("steer_now.zig");
const lifecycle = @import("acp_lifecycle.zig");
const events = @import("turn_lifecycle.zig");

fn steerAcpPrompt(ctx: *anyopaque, arena: Allocator, out: *Io.Writer, output_lock: *Io.Mutex, req: proto.Request, text: []const u8) bool {
    const self: *LiveTurn = @ptrCast(@alignCast(ctx));
    const params = req.params orelse return false;
    if (params != .object) return false;
    const sid = @import("util.zig").strFieldObj(params.object, "sessionId") orelse return false;
    if (!std.mem.eql(u8, sid, self.session_id)) return false;
    const explicit = std.mem.eql(u8, req.method, "_session/steering");
    // The pump borrows the dispatcher's active key only while a steer target
    // is installed. A different keyed submission waits for ordered admission.
    if (!explicit and @import("acp_v2.zig").on()) if (params.object.get("idempotencyKey")) |key| {
        if (key != .null) {
            const v2_prompt = @import("acp_v2_prompt.zig");
            const d = self.dispatch orelse return false;
            const active = d.active_key orelse return false;
            if (v2_prompt.invalid(params, true) != null or !std.mem.eql(u8, &active, &v2_prompt.keyDigest(sid, key.string))) return false;
            output_lock.lockUncancelable(self.root.io);
            defer output_lock.unlock(self.root.io);
            if (req.id != null) proto.writeResult(out, req.id, .{ .messageId = &v2_prompt.keyedId(active) }) catch return true;
            out.flush() catch {};
            return true;
        }
    };
    const can_steer = followups.applies(self.root.provider) and (explicit or !followups.queue);
    if (lifecycle.handleLive(self, arena, out, output_lock, req, text, can_steer)) |handled| return handled;
    if (@import("subagent_steer.zig").isSubagentSteer(text)) {
        const reply = @import("subagent_steer.zig").handleSteerLine(self.root, arena, null, text) catch return false;
        output_lock.lockUncancelable(self.root.io);
        defer output_lock.unlock(self.root.io);
        if (std.mem.eql(u8, req.method, "_session/steering")) {
            proto.writeResult(out, req.id, .{ .outcome = "injected" }) catch return false;
        } else if (@import("acp_v2.zig").on()) {
            var id_buf: [48]u8 = undefined;
            const message_id = @import("acp_v2.zig").mint(&id_buf, "user");
            const prompt = params.object.get("prompt");
            proto.writeResult(out, req.id, .{ .messageId = message_id }) catch return false;
            @import("acp_v2.zig").writeUserMessage(out, self.session_id, message_id, prompt, text) catch return false;
        } else {
            proto.writeResult(out, req.id, .{ .stopReason = "end_turn" }) catch return false;
        }
        proto.writeSessionUpdate(out, self.session_id, reply) catch return false;
        out.flush() catch return false;
        if (self.root.tracer) |tr| tr.note("steer", "an ACP prompt steered a live subagent");
        return true;
    }
    if (!can_steer or !steer_now.sendFollowup(text)) return false;
    // Already enqueued. A broken acknowledgement is not permission to
    // enqueue the same prompt again on the idle dispatcher.
    output_lock.lockUncancelable(self.root.io);
    defer output_lock.unlock(self.root.io);
    if (explicit) {
        proto.writeResult(out, req.id, .{ .outcome = "injected" }) catch return true;
    } else if (@import("acp_v2.zig").on()) {
        var id_buf: [48]u8 = undefined;
        const message_id = @import("acp_v2.zig").mint(&id_buf, "user");
        const prompt = params.object.get("prompt");
        proto.writeResult(out, req.id, .{ .messageId = message_id }) catch return true;
        @import("acp_v2.zig").writeUserMessage(out, self.session_id, message_id, prompt, text) catch return true;
    } else {
        proto.writeResult(out, req.id, .{ .stopReason = "end_turn" }) catch return true;
    }
    out.flush() catch return true;
    if (self.root.tracer) |tr| tr.note("steer", "an ACP follow-up joined the live turn");
    return true;
}

pub const LiveTurn = struct {
    root: *agent_mod.Agent,
    keys: *provider_mod.Keys,
    out: *Io.Writer,
    session_id: []const u8 = "",
    saw_text: bool = false,
    local_catalog_loaded: bool = false,
    prev_turn_id: u64 = 0,
    prev_prompt_fp: [16]u8 = @splat(0),
    inbox: ?*@import("acp_inbox.zig").Inbox = null,
    dispatch: ?*@import("acp_engine.zig").Dispatch = null,
    lifecycle: ?*lifecycle.Turn = null,
    /// Launch `--model`: outranks a loaded session's saved model, as on CLI resume.
    model_override: ?provider_mod.Provider = null,
    /// The context count the last mid-turn meter carried.
    last_meter_used: u64 = 0,
    cancelled_source: ?cancel_source.Source = null,

    /// Mid-turn `usage_update`, only when the count moved since the last one.
    fn stepMeter(ctx: *anyopaque, w: *Io.Writer) void {
        const self: *LiveTurn = @ptrCast(@alignCast(ctx));
        const meter = @import("acp_context_meter.zig");
        const used = self.root.effectiveContextTokens();
        const window = self.root.provider.context;
        if (self.lifecycle) |turn| turn.toolActivity(used);
        if (window == 0 or used == self.last_meter_used) return;
        self.last_meter_used = used;
        meter.writeWithThreshold(w, self.session_id, used, window, meter.knownCostUsd(self.root.io), @import("context_savings.zig").snap(self.root.io), self.root.provider.compactAt()) catch {};
    }

    pub fn bindSession(ctx: *anyopaque, session_id: []const u8) void {
        const self: *LiveTurn = @ptrCast(@alignCast(ctx));
        @import("acp_v2_activity.zig").attach(self.root.io, session_id);
        if (!std.mem.eql(u8, self.session_id, session_id)) {
            self.session_id = self.root.arena.dupe(u8, session_id) catch session_id;
            self.root.lsp_registry = @import("lsp_config.zig").load(self.root.io, self.root.arena);
            @import("lsp_config.zig").root_enabled = self.root.lsp_registry.enabled();
            self.root.invalidateRootTools();
            if (self.session_id.len > 0) {
                @import("presence.zig").noteLabelsFrom(self.root.io, self.root.gpa, self.root.arena, self.root.session_title, self.session_id);
            }
        }
        self.root.last_api_reauth = null;
        self.root.last_api_error_detail = null;
    }

    pub fn errorRecovery(ctx: *anyopaque, err: anyerror) ?@import("auth_recovery.zig").Recovery {
        const self: *LiveTurn = @ptrCast(@alignCast(ctx));
        return switch (err) {
            error.ApiError, error.ProviderAuthenticationFailed => self.root.last_api_reauth,
            else => null,
        };
    }

    pub fn errorDetail(ctx: *anyopaque, err: anyerror) ?@import("provider_error_copy.zig").Detail {
        const self: *LiveTurn = @ptrCast(@alignCast(ctx));
        return switch (err) {
            error.ApiError, error.ProviderQuotaExceeded, error.ProviderAuthenticationFailed, error.ProviderAccessDenied => self.root.last_api_error_detail,
            else => null,
        };
    }

    pub fn errorMessage(ctx: *anyopaque, err: anyerror) []const u8 {
        const self: *LiveTurn = @ptrCast(@alignCast(ctx));
        return describeError(err, self.root.last_api_error);
    }

    pub fn signalCancel() void {
        cancel_source.cancel(cancel_source.takeAcp()); // #728, #1611
    }

    pub fn cancelled() bool {
        return agent_mod.Agent.esc_cancel.load(.acquire);
    }

    pub fn cancelInfo(ctx: *anyopaque) ?@import("acp_engine.zig").Cancellation {
        const self: *LiveTurn = @ptrCast(@alignCast(ctx));
        const source = self.cancelled_source orelse return null;
        return .{ .source = @tagName(source), .message = cancel_source.marker(source) };
    }

    /// One visible info line for the client: a v2 notice, else plain session
    /// text followed by `v1_tail` so the reply that follows starts apart.
    fn writeNotice(self: *LiveTurn, arena: Allocator, output_lock: *Io.Mutex, text: []const u8, v1_tail: []const u8) !void {
        const visible = std.mem.trim(u8, try @import("acp_engine.zig").stripSgr(arena, text), " \t\r\n");
        if (visible.len == 0) return;
        output_lock.lockUncancelable(self.root.io);
        defer output_lock.unlock(self.root.io);
        if (@import("acp_v2.zig").on()) {
            try proto.writeNotification(self.out, "session/update", .{ .sessionId = self.session_id, .update = .{ .sessionUpdate = "notice", .severity = "info", .title = visible } });
        } else try proto.writeSessionUpdate(self.out, self.session_id, try std.mem.concat(arena, u8, &.{ visible, v1_tail }));
        try self.out.flush();
    }

    pub fn run(ctx: *anyopaque, arena: Allocator, text: []const u8) anyerror![]const u8 {
        const self: *LiveTurn = @ptrCast(@alignCast(ctx));
        self.cancelled_source = null;
        var output_lock: Io.Mutex = .init;
        if (self.inbox) |inbox| {
            if (inbox.permission) |bridge| bridge.setOutputLock(&output_lock);
        }
        // clearSteer waits out a steer still using `output_lock`, so this
        // frame outlives every pump-side use of it.
        defer if (self.inbox) |inbox| {
            inbox.clearSteer();
            if (inbox.permission) |bridge| bridge.setOutputLock(null);
        };
        // Receipt marker before any dedup/turn work: a worker that logged its
        // recipe but never this line never received its prompt — the stall is
        // upstream (client dispatch / bootstrap / transport), not in the turn.
        if (self.root.tracer) |tr| tr.note("acp_prompt", self.session_id);
        agent_mod.Agent.prepareRootTurn(); // #753: a prior stream cancel must not steal the continuation
        if (self.inbox) |inbox| {
            if (inbox.permission) |bridge| bridge.begin(self.session_id);
            inbox.beginSession(self.session_id, if (self.lifecycle) |turn| turn.journal.lastTurn() else null);
        }
        defer if (self.inbox) |inbox| {
            if (inbox.permission) |bridge| bridge.cancel();
            inbox.end();
        };
        // An objective sets state AND starts this turn, unlike lifecycle verbs (#1528).
        const goal_pacing = @import("goal_pacing.zig");
        const line = std.mem.trim(u8, text, " \t\r\n");
        const commands = if (self.dispatch) |d| d.commands else true;
        const objective = if (commands) @import("repl_glue.zig").goalPromptFromLine(line) else null;
        const auto = if (commands) try goal_pacing.autonomousFromLine(arena, line, objective, false) else null;
        var clock: goal_pacing.LoopClock = .{};
        defer clock.clear(self.root);
        if (auto) |invocation| {
            var aw: Io.Writer.Allocating = .init(arena);
            try goal_pacing.armAndAnnounce(&clock, self.root, &aw.writer, self.root.arena, @import("util.zig").unixMs(self.root.io), invocation.budget());
            try main_mod.handleCommand(self.root, self.keys, self.root.arena, invocation.goal_line.?, &aw.writer);
            const notice = try @import("acp_engine.zig").stripSgr(arena, aw.writer.buffered());
            output_lock.lockUncancelable(self.root.io);
            defer output_lock.unlock(self.root.io);
            try proto.writeSessionUpdate(self.out, self.session_id, try std.fmt.allocPrint(arena, "{s}\n", .{notice}));
            try self.out.flush();
        }
        const review_prompt = if (commands) review.promptFromLine(text) else null;
        // /issue and /swarm expand to their briefs (ADR 0380). A new prompt disarms a swarm cap; an
        // idle wake, `&` side request or `@agent` steer keeps it (ADR 0383).
        const slash_turn = try @import("slash_turns.zig").expand(arena, if (commands) text else "", .{ .tracer = self.root.tracer });
        if (slash_turn) |st| if (st.swarm) |req| try self.writeNotice(arena, &output_lock, try @import("swarm_cmd.zig").notice(arena, req, false), "\n\n");
        const parent_override = self.root.sys_override;
        const parent_review_mode = self.root.review_mode;
        self.root.review_mode = review_prompt != null;
        defer {
            self.root.review_mode = parent_review_mode;
            self.root.sys_override = parent_override;
        }
        if (review_prompt != null)
            self.root.sys_override = try review.systemPrompt(arena, self.root.sys_normal);
        var context = review.Context.begin(arena, self.root, review_prompt != null);
        defer if (context.restore(self.root)) self.root.rebaseContextMeter();
        if (commands and @import("side_steer.zig").isSideRequest(text))
            return @import("side_steer.zig").spawnSide(self.root, arena, null, text);
        if (commands and @import("subagent_steer.zig").isSubagentSteer(text))
            return @import("subagent_steer.zig").handleSteerLine(self.root, arena, null, text);
        // Match REPL expansion order: review, issue brief, then goal pacing.
        const base_prompt = review_prompt orelse if (slash_turn) |st| st.text else if (auto) |invocation| invocation.prompt else text;
        const prompt = try @import("goal_state.zig").applyGoalSteering(arena, self.root, base_prompt);
        // The shared enqueue path can print line-REPL notices. A worker waking
        // the root must never put that bare text on the JSON-RPC transport.
        var notices: Io.Writer.Allocating = .init(arena);
        defer notices.deinit();
        const enqueued = try @import("turn_dedup.zig").enqueuePrompt(self.root, arena, &notices.writer, prompt, self.lifecycle != null);
        if (enqueued != .stuck and notices.written().len != 0)
            try self.writeNotice(arena, &output_lock, notices.written(), "");
        switch (enqueued) {
            .started => {},
            .skipped => return "",
            .stuck => return @import("turn_dedup.zig").stuck_text,
        }
        if (telemetry.g_telem) |t| t.beginTurn(@intCast(@min(text.len, std.math.maxInt(u32))), self.root.provider.model);
        self.saw_text = false;
        var sink: stream.EventSink = undefined;
        sink.init(self.root.gpa, self.out, &self.session_id, &self.saw_text);
        sink.output_lock = &output_lock;
        sink.output_io = self.root.io;
        sink.step = .{ .ctx = self, .run = stepMeter };
        var compaction: @import("acp_compaction.zig").Sink = .{ .out = self.out, .output_lock = &output_lock, .io = self.root.io, .session_id = self.session_id, .events = &sink.writer };
        @import("acp_compaction.zig").install(&compaction);
        defer @import("acp_compaction.zig").uninstall();
        // Standard progress on the parent tool call by default; the draft
        // child-session stream only when both sides opted in (ADR 0194/0205).
        const draft = self.dispatch != null and self.dispatch.?.subagents and self.dispatch.?.draft_subagents_enabled;
        defer sink.deinit();
        var child_state: @import("acp_subagent_live.zig").State = .{ .out = self.out, .parent = self.session_id, .output_lock = &output_lock, .mode = if (draft) .draft else .progress };
        @import("acp_subagent_live.zig").install(self.root.io, &child_state);
        defer @import("acp_subagent_live.zig").uninstall(self.root.io);
        self.root.out = &sink.writer;
        {
            main_mod.g_gui_mu.lockUncancelable(self.root.io);
            defer main_mod.g_gui_mu.unlock(self.root.io);
            main_mod.g_out = &sink.writer;
        }
        defer {
            main_mod.g_gui_mu.lockUncancelable(self.root.io);
            defer main_mod.g_gui_mu.unlock(self.root.io);
            sink.writer.flush() catch {};
            self.root.out = null;
            main_mod.g_out = null;
        }
        const turn_id: u64 = if (trace.g_traj) |trajectory| blk: {
            const id = trajectory.nextId();
            trajectory.setTurn(id);
            break :blk id;
        } else 0;
        self.root.tools_used.clear(self.root.io);
        self.root.tool_calls_this_turn = 0;
        self.root.model_calls_this_turn = 0;
        const before = turn_trace.begin(self.root, self.root.io);
        turn_trace.recordLive(self.root, text, turn_id, self.prev_turn_id);
        const started = Io.Timestamp.now(self.root.io, .awake);
        // Only accept inline prompts once we know this is a model turn, not
        // a duplicate or a command returning without a delivery boundary.
        self.root.steer_inbox = self.inbox;
        defer self.root.steer_inbox = null;
        if (self.lifecycle != null) try session.saveSession(self.root, self.root.arena, self.root.session_name);
        const prior = events.install(if (self.lifecycle) |turn| turn.begin(self, &output_lock) else null);
        defer _ = events.install(prior);
        defer if (self.lifecycle) |turn| {
            if (!turn.settled) turn.finish(.failed);
        };
        if (self.inbox) |inbox| {
            inbox.setSteer(steerAcpPrompt, self, self.out, &output_lock);
            inbox.mutex.lockUncancelable(inbox.io);
            inbox.watch = self.lifecycle;
            inbox.mutex.unlock(inbox.io);
        }
        const result = providers.runTurnWithFallback(self.root, self.keys, arena, null);
        // Stop accepting steers and join any acknowledgement still in flight
        // before draining the queue into this session's checkpoint (#2043).
        if (self.inbox) |inbox| inbox.clearSteer();
        // Supplemental metadata must not replace the turn outcome or prevent
        // trace/session persistence if the client disconnects. Emit on exit,
        // after the durable work below, while retaining whole-message locking.
        defer {
            main_mod.g_gui_mu.lockUncancelable(self.root.io);
            defer main_mod.g_gui_mu.unlock(self.root.io);
            sink.writer.flush() catch {};
            output_lock.lockUncancelable(self.root.io);
            defer output_lock.unlock(self.root.io);
            @import("acp_usage.zig").writeBestEffortForProvider(self.out, self.session_id, &@import("pricing.zig").g_cost, self.root.io, self.root.provider.id);
        }
        turn_trace.record(self.root, self.root.io, arena, text, turn_id, started, result, self.root.effectiveContextTokens(), before, &self.prev_turn_id, &self.prev_prompt_fp);
        const isolated = context.restore(self.root);
        const msg_alloc = self.root.messageMutationAlloc();
        if (isolated) {
            self.root.review_mode = parent_review_mode;
            self.root.sys_override = parent_override;
            try self.root.messages.append(try messages.textMessage(msg_alloc, "user", text));
            self.root.rebaseContextMeter();
        }
        if (self.inbox != null) {
            // The next ACP prompt may be served by a fresh process. Persist
            // accepted but unconsumed text without starting another turn.
            var waiting = std.array_list.Managed([]const u8).init(msg_alloc);
            defer waiting.deinit();
            steer_now.reclaim(msg_alloc, &waiting);
            if (waiting.items.len != 0) @import("job_wait.zig").followup_pending.store(false, .release);
            for (waiting.items) |line_text|
                try self.root.messages.append(try @import("session_wake.zig").steerMessage(msg_alloc, line_text));
        }
        const final = result catch |err| {
            if (err == error.Interrupted or err == error.Canceled) {
                self.cancelled_source = cancel_source.take(self.root.tracer);
                // As the REPL saves it: the streamed partial reply, then the
                // marker, so the next turn and a session/load see both (ADR 0382).
                if (!isolated) try self.root.messages.append(try messages.textMessage(
                    msg_alloc,
                    "assistant",
                    try cancel_source.interruptedText(msg_alloc, self.root.partial_text.items, self.cancelled_source.?),
                ));
            }
            // #1639: like the REPL, a turn the transport ended keeps its
            // partial reply and says why, so the next prompt (and a resume)
            // sees where the answer stopped instead of no reply at all.
            if (!isolated and (err == error.StreamDropped or err == error.StreamStalled)) {
                const ended = try @import("stream_reconnect.zig").endedEarlyText(msg_alloc, self.root.partial_text.items, err == error.StreamStalled);
                try self.root.messages.append(try messages.textMessage(msg_alloc, "assistant", ended));
            }
            if (isolated) {
                const marker = if (err == error.Interrupted or err == error.Canceled)
                    cancel_source.marker(self.cancelled_source.?)
                else
                    try std.fmt.allocPrint(msg_alloc, "[review ended early: {s}; findings are incomplete]", .{@errorName(err)});
                const partial = std.mem.trim(u8, self.root.partial_text.items, " \t\r\n");
                const report = try std.fmt.allocPrint(msg_alloc, "{s}\n\n{s}", .{ partial, marker });
                try self.root.messages.append(try messages.textMessage(msg_alloc, "assistant", report));
                try sink.writer.flush();
                output_lock.lockUncancelable(self.root.io);
                defer output_lock.unlock(self.root.io);
                try proto.writeSessionUpdate(self.out, self.session_id, marker);
            }
            // #1729: same row as the REPL, so resending this prompt is a new ask.
            try @import("turn_dedup.zig").settleFailedTurn(self.root, arena, err);
            // #753: an API interruption is a failed turn, not a dead ACP
            // process. Save so the next prompt (and a respawn --resume) still
            // sees the tool results and the background-agent ledger.
            session.saveSession(self.root, self.root.arena, self.root.session_name) catch |save_err| {
                if (self.lifecycle != null) return save_err;
            };
            if (self.lifecycle) |turn| turn.finish(if (self.cancelled_source != null) .cancelled else if (@import("root_certificates.zig").ended(self.root)) .failed else if (self.root.last_request_ladder_spent or turn.retry != null) .recoverable else .failed);
            return err;
        };
        // The REPL checkpoints after every turn (mainloop); an ACP host's
        // conversation deserves the same durability. Without this a text-only
        // turn reached .graff/sessions only at stdin EOF, and a tab the host
        // killed never did. The root arena, not this turn's: the queued write
        // outlives the turn.
        if (isolated)
            try self.root.messages.append(try messages.textMessage(msg_alloc, "assistant", final));
        // A v2 host may tear down the process as soon as it sees idle and
        // resume the session in a different process for the very next prompt.
        if (self.lifecycle != null or @import("acp_v2.zig").on()) {
            try session.saveSession(self.root, self.root.arena, self.root.session_name);
        } else {
            session.saveSessionAsync(self.root, self.root.arena, self.root.session_name) catch {};
        }
        if (self.lifecycle) |turn| turn.finish(if (cancelled() or @import("acp_engine.zig").cancel_flag.load(.acquire)) .cancelled else if (self.root.yielded != null) .yielded else .completed);
        // saw_text is "the LAST streamed event was answer text" (tool events
        // reset it in the sink): a turn that ended mid-text already delivered
        // the answer; one that ended on tools (attempt_completion flows) has
        // its answer only in `final`, so that must still go on the wire.
        if (self.saw_text) return "";
        // A streamed preamble and the final answer are separate paragraphs;
        // without the break the client renders "…answering.The three files…".
        if (final.len > 0 and sink.streamed_any)
            return try std.fmt.allocPrint(arena, "\n\n{s}", .{final});
        return final;
    }
};

/// What an ACP client shows for a failed turn. An exhausted empty-reply retry
/// carries its own explanation (#1802); a bare error name told the user nothing.
/// #1893: an exhausted output-length continuation is the same shape of loss —
/// the work is partial and kept, and the next message resumes it — so it reuses
/// the explanation agent_length already prints on the line REPL instead of
/// handing the client `OutputLengthExceeded` and no way to act on it.
pub fn describeError(err: anyerror, last_api_error: ?[]const u8) []const u8 {
    return switch (err) {
        error.ApiError, error.ProviderQuotaExceeded, error.ProviderAuthenticationFailed, error.ProviderAccessDenied => last_api_error orelse "Provider request failed",
        error.RunBudgetExhausted => last_api_error orelse "Run budget reached",
        error.EmptyCompletion => last_api_error orelse @import("agent_empty_completion.zig").exhausted_text,
        error.OutputLengthExceeded => last_api_error orelse @import("agent_length.zig").exhausted_message,
        // ADR 0382: the request ladder words why it gave up; a client showed
        // only the bare error name.
        error.StreamStalled => last_api_error orelse "stream stalled: the provider stopped sending before the response completed",
        error.StreamDropped => last_api_error orelse "stream dropped: the provider closed the connection before the response completed",
        else => @errorName(err),
    };
}

test "describeError words a stalled or dropped stream instead of naming the error" {
    try std.testing.expect(std.mem.indexOf(u8, describeError(error.StreamDropped, null), "closed the connection") != null);
    try std.testing.expect(std.mem.indexOf(u8, describeError(error.StreamStalled, null), "stopped sending") != null);
    try std.testing.expectEqualStrings("waited 90s", describeError(error.StreamStalled, "waited 90s"));
    try std.testing.expectEqualStrings("Unexpected", describeError(error.Unexpected, "stale"));
}

test "ACP explicit steering acknowledges injection and respects session and queue mode" {
    const saved_queue = followups.queue;
    defer followups.queue = saved_queue;
    followups.queue = false;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var lock: Io.Mutex = .init;
    var root: agent_mod.Agent = undefined;
    root.io = std.testing.io;
    root.tracer = null;
    root.provider = .{ .id = "openai", .kind = .responses, .auth = .bearer, .url = "", .api_key = "k", .model = "gpt-6", .context = 100_000 };
    var live: LiveTurn = .{ .root = &root, .keys = undefined, .out = &out.writer, .session_id = "s" };
    var received = std.array_list.Managed([]const u8).init(std.testing.allocator);
    defer {
        steer_now.reclaim(std.testing.allocator, &received);
        for (received.items) |text| std.testing.allocator.free(text);
        received.deinit();
    }
    const req = proto.parseRequest(a, "{\"id\":7,\"method\":\"_session/steering\",\"params\":{\"sessionId\":\"s\",\"prompt\":\"change direction\"}}").?;
    try std.testing.expect(steerAcpPrompt(&live, a, &out.writer, &lock, req, "change direction"));
    try std.testing.expect(std.mem.indexOf(u8, out.writer.buffered(), "\"outcome\":\"injected\"") != null);
    steer_now.reclaim(std.testing.allocator, &received);
    try std.testing.expectEqual(@as(usize, 1), received.items.len);
    try std.testing.expectEqualStrings("change direction", received.items[0]);
    out.clearRetainingCapacity();
    live.session_id = "other";
    try std.testing.expect(!steerAcpPrompt(&live, a, &out.writer, &lock, req, "wrong session"));
    live.session_id = "s";
    followups.queue = true;
    var ordinary = req;
    ordinary.method = "session/prompt";
    try std.testing.expect(!steerAcpPrompt(&live, a, &out.writer, &lock, ordinary, "queued"));
    try std.testing.expectEqual(@as(usize, 0), out.writer.buffered().len);
    try std.testing.expect(!steer_now.queued());
    // An explicit user Steer action overrides the automatic delivery preference.
    try std.testing.expect(steerAcpPrompt(&live, a, &out.writer, &lock, req, "manual steer"));
    steer_now.reclaim(std.testing.allocator, &received);
    try std.testing.expectEqualStrings("manual steer", received.items[1]);
}

test "#1802: an exhausted empty-reply retry is explained, not named" {
    const exhausted = @import("agent_empty_completion.zig").exhausted_text;
    try std.testing.expectEqualStrings(exhausted, describeError(error.EmptyCompletion, exhausted));
    try std.testing.expectEqualStrings(exhausted, describeError(error.EmptyCompletion, null));
    try std.testing.expect(std.mem.indexOf(u8, exhausted, "6 times") != null);
    try std.testing.expectEqualStrings("Provider request failed", describeError(error.ApiError, null));
    try std.testing.expectEqualStrings("Interrupted", describeError(error.Interrupted, "stale"));
}

test "#1893: an exhausted output-length continuation is explained, not named" {
    const length = @import("agent_length.zig");
    // The exhaustion branch calls sayApiError first, so last_api_error already
    // holds the same sentence the line REPL prints before it aborts the turn.
    try std.testing.expectEqualStrings(length.exhausted_message, describeError(error.OutputLengthExceeded, length.exhausted_message));
    // No parked detail (arena failure, or a producer that never spoke): still
    // the explanation, never the bare error name the issue reported.
    try std.testing.expectEqualStrings(length.exhausted_message, describeError(error.OutputLengthExceeded, null));
    try std.testing.expect(!std.mem.eql(u8, describeError(error.OutputLengthExceeded, null), @errorName(error.OutputLengthExceeded)));
    try std.testing.expect(std.mem.indexOf(u8, describeError(error.OutputLengthExceeded, null), "partial") != null);
}

test "session/prompt receipt is traced even when dedup skips the turn" {
    const dedup = @import("turn_dedup.zig");
    dedup.resetForTest();
    defer dedup.resetForTest();
    @import("side_steer.zig").resetForTest();
    defer @import("side_steer.zig").resetForTest();
    const interactive = @import("subagent_interactive.zig");
    const was_notice = interactive.line_notice;
    interactive.line_notice = false;
    defer interactive.line_notice = was_notice;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var aw: Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var tracer: trace.Tracer = .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .out = &aw.writer,
        .start = Io.Timestamp.now(std.testing.io, .awake),
    };
    var root: agent_mod.Agent = .{
        .gpa = std.testing.allocator,
        .arena = a,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = "xai", .kind = .openai, .auth = .bearer, .url = "", .api_key = "k", .model = "grok-4.6", .context = 100_000 },
        .messages = std.json.Array.init(a),
        .sub = false,
        .label = "test",
        .out = null,
        .tracer = &tracer,
    };
    try root.messages.append(try messages.textMessage(a, "user", "hi"));
    var keys: provider_mod.Keys = .{ .values = @splat(null) };
    var out_buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var live: LiveTurn = .{ .root = &root, .keys = &keys, .out = &out, .session_id = "s1" };
    // A back-to-back duplicate skips the model turn entirely — the receipt
    // marker must already be in the trace, or a skipped prompt is
    // indistinguishable from one the worker never received.
    try std.testing.expectEqualStrings("", try LiveTurn.run(&live, a, "hi"));
    const logged = aw.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, logged, "\"acp_prompt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, logged, "s1") != null);
}
