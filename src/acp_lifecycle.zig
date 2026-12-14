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
const field = @import("util.zig").strFieldObj;
const eql = std.mem.eql;

fn nonce(io: Io) [32]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

fn opted(obj: std.json.ObjectMap) bool {
    if (obj.contains("clientUserMessageId") or obj.contains("expectedTurnId")) return true;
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
        error.StaleTurn, error.MessageConflict, error.InvalidReceipt, error.TextPromptRequired, error.InvalidSessionName => -32602,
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
    if (!status and !opted(obj)) return false;
    const sid = field(obj, "sessionId") orelse return reject(w, req, error.InvalidSessionName);
    if (d.closed or d.session_id == null or !eql(u8, d.session_id.?, sid) or !eql(u8, sid, live.root.session_name)) {
        if (req.id != null) try proto.writeUnknownSession(w, req.id, sid);
        return true;
    }
    if (obj.contains("expectedTurnId")) return reject(w, req, error.StaleTurn);
    if (eql(u8, req.method, "_session/steering")) return false;
    var journal = receipts.Journal.open(live.root.gpa, live.root.io, sid) catch |err| return reject(w, req, err);
    var transferred = false;
    defer if (!transferred) journal.deinit();
    if (status) {
        if (req.id != null) try writeStatus(arena, w, req, &journal, null);
        return true;
    }
    const prompt = obj.get("prompt");
    if (!@import("acp_inbox.zig").plainPrompt(prompt)) return reject(w, req, error.TextPromptRequired);
    const text = try proto.flattenPrompt(arena, prompt);
    if (!supported(obj, text)) return reject(w, req, error.TextPromptRequired);
    const generated = nonce(live.root.io);
    const mid = messageId(obj, &generated) catch |err| return reject(w, req, err);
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
    if (!status and !targeted and !opted(obj) and (live.lifecycle == null or !supported(obj, text))) return null;
    lock.lockUncancelable(live.root.io);
    defer lock.unlock(live.root.io);
    defer w.flush() catch {};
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

fn writeStatus(arena: Allocator, w: *Io.Writer, req: proto.Request, j: *const receipts.Journal, live: ?*const Turn) !void {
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
    try proto.writeResult(w, req.id, .{
        .turnId = if (rows.len != 0) rows[rows.len - 1].turn else "",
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
        } else proto.writeNotification(self.out, "graff/turn", base) catch {};
    }

    pub fn begin(self: *Turn, live: *LiveTurn, lock: *Io.Mutex) events.Observer {
        self.lock = lock;
        lock.lockUncancelable(self.journal.io);
        defer lock.unlock(self.journal.io);
        self.update(.preparing, null);
        self.receipt(self.root());
        self.out.flush() catch {};
        return .{ .owner = live.root, .ctx = self, .notify = observe };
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
            .phase => |p| {
                if (p == .requesting) self.submitted(self.first);
                self.update(p, null);
            },
            .retry => |r| self.update(if (r.offline) .offline else .retrying, r.detail),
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
        const outcome = if (self.failed_write) .recoverable else result;
        self.settled = true;
        self.journal.settle(self.first, outcome, self.seq + 1) catch {
            self.update(.recoverable, null);
            self.out.flush() catch {};
            return;
        };
        for (self.journal.rows()[self.first..]) |row| self.receipt(row);
        self.update(switch (outcome) {
            .pending => unreachable,
            .completed => .completed,
            .yielded => .yielded,
            .failed => .failed,
            .cancelled => .cancelled,
            .recoverable => .recoverable,
        }, null);
        self.out.flush() catch {};
    }
};
