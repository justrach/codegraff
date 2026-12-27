//! Opt-in ACP lifecycle. The dispatch thread owns a turn until its inbox
//! callbacks have all returned. The same lock orders acknowledgements, status
//! queries, receipt mutations and observations from the executing thread.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("acp_protocol.zig");
const v2 = @import("acp_v2.zig");
const LiveTurn = @import("acp_live_turn.zig").LiveTurn;
const events = @import("turn_lifecycle.zig");
const receipts = @import("acp_receipts.zig");
const progress = @import("turn_progress.zig");
const control = @import("live_control.zig");
const followups = @import("followups.zig");
const field = @import("util.zig").strFieldObj;
const eql = std.mem.eql;

fn nonce(io: Io) [32]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

fn opted(obj: std.json.ObjectMap) bool {
    if (obj.contains("clientUserMessageId") or obj.contains("expectedTurnId") or obj.contains("resumeFromTurnId")) return true;
    const meta = obj.get("_meta") orelse return false;
    if (meta != .object) return false;
    const flag = meta.object.get("graff/lifecycle") orelse return false;
    return flag == .bool and flag.bool;
}

fn messageId(obj: std.json.ObjectMap, fallback: []const u8) ![]const u8 {
    if (!obj.contains("clientUserMessageId")) return fallback;
    const mid = field(obj, "clientUserMessageId") orelse return error.InvalidReceipt;
    if (mid.len == 0 or mid.len > 1024) return error.InvalidReceipt;
    return mid;
}

fn reject(w: *Io.Writer, req: proto.Request, err: anyerror) !bool {
    const code: i32 = switch (err) {
        error.StaleTurn, error.ReviewRequired, error.MessageConflict, error.InvalidReceipt, error.TextPromptRequired, error.InvalidSessionName => -32602,
        else => proto.err_internal,
    };
    if (req.id != null) try proto.writeError(w, req.id, code, @errorName(err));
    return true;
}

fn ack(w: *Io.Writer, req: proto.Request, id: []const u8) !void {
    if (req.id == null) return;
    if (eql(u8, req.method, "_session/steering")) {
        try proto.writeResult(w, req.id, .{ .outcome = "injected" });
    } else if (v2.on()) {
        try proto.writeResult(w, req.id, .{ .messageId = id });
    } else try proto.writeResult(w, req.id, .{ .stopReason = "end_turn" });
}

fn supported(obj: std.json.ObjectMap, text: []const u8) bool {
    const line = std.mem.trimStart(u8, text, " \r\n\t");
    if (line.len == 0 or line[0] == '/' or @import("subagent_steer.zig").isSubagentSteer(text) or
        @import("side_steer.zig").isSideRequest(text) or @import("attachment_refs.zig").find(text) != null) return false;
    if (obj.get("_meta")) |meta| if (meta == .object and meta.object.contains("harness/room")) return false;
    return true;
}

/// Invoked after session validation and before either ACP version can accept
/// the prompt. A turn-targeted update must never become a fresh idle prompt.
pub fn admit(ctx: *anyopaque, arena: Allocator, w: *Io.Writer, req: proto.Request) !bool {
    const live: *LiveTurn = @ptrCast(@alignCast(ctx));
    const d = live.dispatch.?;
    const status = eql(u8, req.method, "graff/status");
    const params = req.params orelse return reject(w, req, error.InvalidSessionName);
    if (params != .object) return reject(w, req, error.InvalidSessionName);
    const obj = params.object;
    const discard = eql(u8, req.method, "graff/discard");
    if (!status and !discard and (!opted(obj) or (v2.on() and field(obj, "idempotencyKey") != null))) return false;
    const sid = field(obj, "sessionId") orelse return reject(w, req, error.InvalidSessionName);
    if (d.closed or d.session_id == null or !eql(u8, d.session_id.?, sid) or !eql(u8, sid, live.root.session_name)) {
        if (req.id != null) try proto.writeUnknownSession(w, req.id, sid);
        return true;
    }
    if (!discard and obj.contains("expectedTurnId")) return reject(w, req, error.StaleTurn);
    if (eql(u8, req.method, "_session/steering")) return false;
    var journal = receipts.Journal.open(live.root.gpa, live.root.io, sid) catch |err| return reject(w, req, err);
    var transferred = false;
    defer if (!transferred) journal.deinit();
    if (discard) {
        if (req.id == null) return true;
        journal.discard(field(obj, "expectedTurnId") orelse "") catch |err| return reject(w, req, err);
        @import("session_recovery.zig").dismissed(live.root);
    }
    if (status or discard) {
        if (req.id != null) try writeStatus(arena, w, req, &journal, null);
        return true;
    }
    const prompt = obj.get("prompt");
    if (!@import("acp_inbox.zig").plainPrompt(prompt)) return reject(w, req, error.TextPromptRequired);
    const text = try proto.flattenPrompt(arena, prompt);
    if (!supported(obj, text)) return reject(w, req, error.TextPromptRequired);
    const generated = nonce(live.root.io);
    const mid = messageId(obj, &generated) catch |err| return reject(w, req, err);
    // Resume is a new, explicit continuation in the loaded conversation.
    // Never feed old receipt bodies or reconstruct a tool invocation. A
    // retried ID still goes through put's normal collision/deduplication.
    if (!journal.index.contains(mid)) {
        if (obj.contains("resumeFromTurnId")) {
            if (!obj.contains("clientUserMessageId") or !journal.interrupted() or
                !eql(u8, field(obj, "resumeFromTurnId") orelse "", journal.lastTurn())) return reject(w, req, error.StaleTurn);
            if (journal.reviewRequired()) return reject(w, req, error.ReviewRequired);
        }
        if (journal.interrupted() and journal.ledger != null and journal.reviewRequired())
            return reject(w, req, error.ReviewRequired);
    }
    const turn = try arena.create(Turn);
    const tid = nonce(live.root.io);
    const first = journal.rows().len;
    const added = journal.put(mid, &tid, text, .queued) catch |err| return reject(w, req, err);
    if (!added) {
        try ack(w, req, mid);
        return true;
    }
    transferred = true;
    turn.* = .{ .journal = journal, .first = first, .sid = sid, .out = w };
    d.admitted_id = turn.root().id;
    live.lifecycle = turn;
    return false;
}

/// Return false only before admission. Once committed, a broken reply pipe
/// must not put a second copy on the dispatch queue.
pub fn handleLive(live: *LiveTurn, arena: Allocator, w: *Io.Writer, lock: *Io.Mutex, req: proto.Request, text: []const u8, can_steer: bool) ?bool {
    const obj = req.params.?.object;
    const status = eql(u8, req.method, "graff/status");
    const targeted = obj.contains("expectedTurnId");
    const recovery = obj.contains("resumeFromTurnId") or eql(u8, req.method, "graff/discard");
    if (!status and !targeted and !recovery and !opted(obj) and (live.lifecycle == null or !supported(obj, text))) return null;
    lock.lockUncancelable(live.root.io);
    defer lock.unlock(live.root.io);
    defer w.flush() catch {};
    if (recovery) return reject(w, req, error.StaleTurn) catch true;
    const turn = live.lifecycle orelse {
        if (status) {
            // An idle job wake has no client prompt. It must not hide the
            // checkpoint for the last client turn racing the status request.
            if (req.id == null) return true;
            if (!eql(u8, live.session_id, live.root.session_name)) return reject(w, req, error.InvalidSessionName) catch true;
            var saved = receipts.Journal.open(live.root.gpa, live.root.io, live.session_id) catch |err| return reject(w, req, err) catch true;
            defer saved.deinit();
            writeStatus(arena, w, req, &saved, null) catch {};
            return true;
        }
        if (targeted) return reject(w, req, error.StaleTurn) catch true;
        return false;
    };
    if (status) {
        if (req.id != null) writeStatus(arena, w, req, &turn.journal, turn) catch {};
        return true;
    }
    if (targeted and (!can_steer or !eql(u8, field(obj, "expectedTurnId") orelse "", turn.root().turn)))
        return reject(w, req, error.StaleTurn) catch true;
    if (!can_steer) return false;
    if (!supported(obj, text)) return reject(w, req, error.TextPromptRequired) catch true;
    const generated = nonce(live.root.io);
    const mid = messageId(obj, &generated) catch |err| return reject(w, req, err) catch true;
    const added = turn.journal.put(mid, turn.root().turn, text, .queued) catch |err| return reject(w, req, err) catch true;
    if (added) {
        if (!@import("steer_now.zig").sendFollowup(text)) {
            turn.journal.set(mid, .interrupted) catch {};
            return reject(w, req, error.SteeringUnavailable) catch true;
        }
        turn.receipt(turn.journal.rows()[turn.journal.rows().len - 1]);
    }
    ack(w, req, mid) catch return true;
    if (added and v2.on() and eql(u8, req.method, "session/prompt"))
        v2.writeUserMessage(w, turn.sid, mid, obj.get("prompt"), text) catch return true;
    return true;
}

const Row = struct { messageId: []const u8, turnId: []const u8, state: receipts.State, pendingText: ?[]const u8 = null };

fn writeStatus(arena: Allocator, w: *Io.Writer, req: proto.Request, j: *const receipts.Journal, live: ?*Turn) !void {
    const inspect = req.params.?.object.get("includePendingText");
    const include_text = inspect != null and inspect.? == .bool and inspect.?.bool;
    const rows = j.rows();
    const result = try arena.alloc(Row, rows.len);
    for (rows, result, 0..) |row, *dest, i| {
        // Orphaned receipts are evidence for an explicit recovery decision,
        // not authorization to replay a prompt or a tool after a crash.
        const active = live != null and i >= live.?.first;
        dest.* = .{ .messageId = row.id, .turnId = row.turn, .state = if (active) row.state else switch (row.state) {
            .queued => .interrupted,
            .submitted => .uncertain,
            else => row.state,
        } };
        if (include_text and !active and (dest.state == .interrupted or dest.state == .uncertain)) dest.pendingText = row.text;
    }
    const phase: []const u8 = if (live) |t| @tagName(t.phase) else if (rows.len == 0) "idle" else if (j.outcome == .pending) "recoverable" else @tagName(j.outcome);
    const gate = if (live != null) control.snapshot() else null;
    try proto.writeResult(w, req.id, .{
        .turnId = j.lastTurn(),
        .liveControl = gate,
        .progress = if (live) |t| t.snapshot(t.now(), gate.?.paused) else null,
        .checkpoint = if (j.ledger) |l| try l.view(arena, @import("util.zig").unixMs(j.io)) else null,
        .canResume = live == null and j.interrupted() and !j.reviewRequired(),
        .reviewRequired = live == null and j.interrupted() and j.reviewRequired(),
        .canDiscard = live == null and j.interrupted(),
        .phase = phase,
        .seq = if (live) |t| t.seq else j.seq,
        .retry = if (live) |t| t.retry else null,
        .receipts = result,
    });
}

pub const Turn = struct {
    journal: receipts.Journal,
    first: usize,
    sid: []const u8,
    out: *Io.Writer,
    lock: *Io.Mutex = undefined,
    phase: events.Phase = .preparing,
    seq: u64 = 0,
    retry: ?events.Retry = null,
    settled: bool = false,
    failed_write: bool = false,
    watch: progress.Watch = undefined,
    agent: *@import("agent.zig").Agent = undefined,

    fn now(self: *const Turn) i64 {
        return Io.Timestamp.now(self.journal.io, .awake).toMilliseconds();
    }

    // Called only from the executing thread, never from the inbox timers.
    fn sample(self: *Turn) void {
        const a = self.agent;
        self.watch.window = a.provider.context;
        self.watch.threshold = a.provider.compactAt();
        self.watch.tokens = a.effectiveContextTokens();
        self.watch.can_steer = followups.applies(a.provider) and !followups.queue;
    }

    fn snapshot(self: *Turn, at: i64, paused: bool) progress.Snapshot {
        // A parked turn is awaiting explicit resume, not a model stall or a question.
        var info = self.watch.snapshot(at, self.phase, self.retry, paused or @import("acp_ask.zig").isWaiting(self.journal.io));
        if (paused) info.action = .wait;
        return info;
    }

    /// Called under the output lock from the live tool event sink.
    pub fn toolActivity(self: *Turn, used: usize) void {
        if (self.seq == 0 or self.settled) return;
        self.watch.last = self.now();
        self.watch.tokens = used;
    }

    pub fn tick(self: *Turn) void {
        self.lock.lockUncancelable(self.journal.io);
        defer self.lock.unlock(self.journal.io);
        const at = self.now();
        if (self.settled or !self.watch.due(at)) return;
        const gate = control.snapshot();
        proto.writeNotification(self.out, "graff/progress", .{
            .sessionId = self.sid,
            .turnId = self.root().turn,
            .seq = self.seq,
            .phase = self.phase,
            .liveControl = gate,
            .progress = self.snapshot(at, gate.paused),
            .retry = self.retry,
        }) catch return;
        self.out.flush() catch {};
    }

    fn checkpoint(ctx: *anyopaque, names: ?[]const []const u8) anyerror!void {
        const self: *Turn = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.journal.io);
        defer self.lock.unlock(self.journal.io);
        errdefer self.failed_write = true;
        if (self.failed_write) return error.ReceiptWriteFailed;
        try self.journal.checkpoint(names);
        self.sample();
        self.watch.tools(names != null);
        self.watch.last = self.now();
    }

    fn root(self: *const Turn) receipts.Entry {
        return self.journal.rows()[self.first];
    }

    pub fn deinit(self: *Turn) void {
        if (!self.settled) self.finish(.failed);
        self.journal.deinit();
    }

    fn receipt(self: *Turn, row: receipts.Entry) void {
        proto.writeNotification(self.out, "graff/receipt", .{
            .sessionId = self.sid,
            .turnId = row.turn,
            .messageId = row.id,
            .state = row.state,
        }) catch {};
    }

    fn update(self: *Turn, next: events.Phase, retry: ?events.Retry) void {
        if (self.seq != 0 and self.phase == next and retry == null) return;
        if (self.seq != 0 or next == .preparing) self.watch.transition(self.now(), next);
        self.phase = next;
        self.seq += 1;
        self.retry = retry;
        const base = .{ .sessionId = self.sid, .turnId = self.root().turn, .seq = self.seq, .phase = next };
        if (retry) |r| {
            proto.writeNotification(self.out, "graff/turn", .{
                .sessionId = base.sessionId,
                .turnId = base.turnId,
                .seq = base.seq,
                .phase = next,
                .reason = r.reason,
                .attempt = r.attempt,
                .limit = r.limit,
                .delayMs = r.delayMs,
                .willRetry = r.willRetry,
            }) catch {};
        } else if (self.settled and self.seq > 1) {
            var report = self.watch.report(self.now(), @import("task_health.zig").current(self.agent));
            if (next != .completed and report.verification == .verified) report.verification = .unverified;
            proto.writeNotification(self.out, "graff/turn", .{
                .sessionId = base.sessionId,
                .turnId = base.turnId,
                .seq = base.seq,
                .phase = next,
                .contextTokens = self.watch.tokens,
                .reclaimedBytes = self.watch.reclaimed,
                .compactedTokens = self.watch.compacted,
                .toolTokens = self.watch.tool_tokens,
                .report = report,
            }) catch {};
        } else proto.writeNotification(self.out, "graff/turn", base) catch {};
    }

    pub fn begin(self: *Turn, live: *LiveTurn, lock: *Io.Mutex) events.Observer {
        self.lock = lock;
        lock.lockUncancelable(self.journal.io);
        defer lock.unlock(self.journal.io);
        self.watch = .init(self.now());
        self.agent = live.root;
        self.sample();
        self.update(.preparing, null);
        self.receipt(self.root());
        self.out.flush() catch {};
        return .{ .owner = live.root, .ctx = self, .notify = observe, .checkpoint = checkpoint };
    }

    fn submitted(self: *Turn, i: usize) void {
        const row = self.journal.rows()[i];
        if (row.state != .queued) return;
        self.journal.set(row.id, .submitted) catch {
            self.failed_write = true;
            return;
        };
        self.receipt(self.journal.rows()[i]);
    }

    fn observe(ctx: *anyopaque, event: events.Event) void {
        const self: *Turn = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.journal.io);
        defer self.lock.unlock(self.journal.io);
        switch (event) {
            .response => {
                self.watch.work.response();
                self.watch.last = self.now();
                return;
            },
            .results => |data| {
                self.journal.staged.stage(data.batch);
                self.watch.work.results(data.calls, data.batch);
                self.watch.last = self.now();
                return;
            },
            .activity => {
                self.watch.last = self.now();
                return;
            },
            .reclaimed => |bytes| {
                self.watch.reclaimed +|= bytes;
                self.watch.last = self.now();
                self.sample();
                return;
            },
            .phase => |p| {
                if (p == .compacting) self.watch.compact_room = self.agent.compact_steer_room;
                if (p == .requesting or p == .settling) self.sample();
                if (p == .requesting) self.submitted(self.first);
                self.update(p, null);
            },
            .retry => |r| {
                self.watch.work.retry(r.detail, r.offline);
                self.update(if (r.offline) .offline else .retrying, r.detail);
            },
            .applied => |text| {
                // Queue order disambiguates intentional identical follow-ups.
                for (self.journal.rows()[self.first + 1 ..], self.first + 1..) |row, i| {
                    if (row.state == .queued and eql(u8, row.text, text)) {
                        self.submitted(i);
                        break;
                    }
                }
            },
        }
        self.out.flush() catch {};
    }

    /// Inbox closed, no acknowledgement callbacks in flight. Publish the
    /// terminal state only after the session checkpoint has returned.
    pub fn finish(self: *Turn, result: receipts.Outcome) void {
        // Early admission failures have no live output mutex. Once begin
        // ran, finish is called inside LiveTurn.run, never after it returns.
        const started = self.seq > 0;
        if (started) self.lock.lockUncancelable(self.journal.io);
        defer if (started) self.lock.unlock(self.journal.io);
        const incomplete = self.journal.ledger != null and self.journal.ledger.?.pending != 0;
        const outcome = if (self.failed_write or (incomplete and (result == .completed or result == .yielded))) .recoverable else result;
        self.settled = true;
        self.journal.settle(self.first, outcome, self.seq + 1) catch {
            self.update(.recoverable, null);
            self.out.flush() catch {};
            return;
        };
        for (self.journal.rows()[self.first..]) |row| self.receipt(row);
        self.update(switch (outcome) {
            .pending, .discarded => unreachable,
            .completed => .completed,
            .yielded => .yielded,
            .failed => .failed,
            .cancelled => .cancelled,
            .recoverable => .recoverable,
        }, null);
        self.out.flush() catch {};
    }
};
