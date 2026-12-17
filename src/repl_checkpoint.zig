//! Line-terminal adapter for the same opt-in execution journal as ACP.
//! No terminal control sequences, synthetic prompts, or replay on session load.
const std = @import("std");
const Io = std.Io;
const Ctx = @import("mainloop.zig").Ctx;
const events = @import("turn_lifecycle.zig");
const receipts = @import("acp_receipts.zig");
const session = @import("session.zig");
const Watch = @import("turn_progress.zig").Watch;
const display = @import("turn_display.zig");
const pulse = @import("tool_pulse.zig");
const eql = std.mem.eql;

pub const Control = struct {
    enabled: bool = false,
    journal: ?receipts.Journal = null,

    fn open(ctx: *Ctx) !receipts.Journal {
        return receipts.Journal.open(ctx.gpa, ctx.io, ctx.root.session_name);
    }

    pub fn command(self: *Control, ctx: *Ctx, line: []const u8) !bool {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        if (!eql(u8, words.next() orelse "", "/checkpoint")) return false;
        const cmd = words.next() orelse "status";
        const target = words.next();
        defer ctx.out.flush() catch {};
        if (words.next() != null or (target != null and !eql(u8, cmd, "discard"))) {
            try ctx.out.writeAll("Usage: /checkpoint [on|off|status|discard TURN_ID]\n");
            return true;
        }
        if (eql(u8, cmd, "off")) {
            self.enabled = false;
            try ctx.out.writeAll("Execution checkpoints off. Saved checkpoints are unchanged.\n");
            return true;
        }
        var j = open(ctx) catch |err| {
            try ctx.out.print("Checkpoint unavailable: {s}\n", .{@errorName(err)});
            return true;
        };
        defer j.deinit();
        if (eql(u8, cmd, "on")) {
            self.enabled = true;
            try ctx.out.writeAll("Execution checkpoints on. Use /checkpoint to inspect the last turn.\n");
        } else if (eql(u8, cmd, "discard")) {
            j.discard(target orelse "") catch |err| {
                try ctx.out.print("Cannot discard: {s}. Check /checkpoint for the interrupted turn ID.\n", .{@errorName(err)});
                return true;
            };
            @import("session_recovery.zig").dismissed(ctx.root);
            try ctx.out.writeAll("Recovery dismissed. Files and history were not rolled back.\n");
        } else if (!eql(u8, cmd, "status")) {
            try ctx.out.writeAll("Usage: /checkpoint [on|off|status|discard TURN_ID]\n");
            return true;
        }
        if (j.ledger) |ledger| {
            const view = try ledger.view(ctx.gpa, @import("util.zig").unixMs(ctx.io));
            defer ctx.gpa.free(view.recent);
            try ctx.out.print("Checkpoint {s} · {s} · {d}s ago · {d} results saved · {d} unconfirmed\n", .{
                j.lastTurn(), if (j.outcome == .pending) "recoverable" else @tagName(j.outcome), @divTrunc(view.ageMs, 1000), view.resultsSaved, view.unconfirmed,
            });
            for (view.recent) |step| try ctx.out.print("  {s} · {s}\n", .{ @tagName(step.tool), @tagName(step.state) });
            if (j.interrupted()) try ctx.out.writeAll(if (j.reviewRequired())
                "Review possible effects before /checkpoint discard TURN_ID. Nothing will be replayed.\n"
            else
                "Continue with a fresh instruction. Nothing will be replayed.\n");
        } else try ctx.out.writeAll("No execution checkpoint in this session. Use /checkpoint on to start tracking.\n");
        return true;
    }

    /// Acquire before appending to history, and hold through settlement. A
    /// skipped side request must not leave the session locked on the next read.
    pub fn blocked(self: *Control, ctx: *Ctx) !bool {
        if (!self.enabled or ctx.root.review_mode) return false;
        self.journal = open(ctx) catch |err| {
            try ctx.out.print("Checkpoint unavailable: {s}; prompt not sent.\n", .{@errorName(err)});
            try ctx.out.flush();
            return true;
        };
        if (self.journal.?.interrupted() and self.journal.?.reviewRequired()) {
            self.close();
            try ctx.out.writeAll("Check /checkpoint and review unconfirmed tool effects first. Prompt not sent.\n");
            try ctx.out.flush();
            return true;
        }
        return false;
    }

    pub fn close(self: *Control) void {
        if (self.journal) |*j| j.deinit();
        self.journal = null;
    }

    pub fn runTurn(self: *Control, ctx: *Ctx, text: []const u8) anyerror![]const u8 {
        const run = @import("providers.zig").runTurnWithFallback;
        if (!ctx.interactive or @import("main.zig").json_mode) return run(ctx.root, ctx.keys, ctx.arena, ctx.out);
        var monitor: Monitor = .{ .io = ctx.io, .root = ctx.root, .watch = .init(now(ctx.io)), .journal = if (self.journal) |*j| j else null };
        const previous = display.active;
        defer display.active = previous;
        if (monitor.journal) |j| {
            var random: [16]u8 = undefined;
            ctx.io.random(&random);
            const tid = std.fmt.bytesToHex(random, .lower);
            monitor.first = j.rows().len;
            if (!try j.put(&tid, &tid, text, .submitted)) return error.MessageConflict;
            try session.saveSession(ctx.root, ctx.arena, ctx.root.session_name);
        }
        const old = events.install(.{ .owner = ctx.root, .ctx = &monitor, .notify = Monitor.observe, .checkpoint = if (monitor.journal != null) Monitor.checkpoint else null });
        defer _ = events.install(old);
        var timer = ctx.io.concurrent(Monitor.run, .{&monitor}) catch null;
        const result = run(ctx.root, ctx.keys, ctx.arena, ctx.out);
        if (timer) |*future| future.cancel(ctx.io);
        if (monitor.journal) |j| {
            const outcome: receipts.Outcome = if (result) |_| if (j.ledger.?.pending == 0) .completed else .recoverable else |err| switch (err) {
                error.Canceled, error.Interrupted => .cancelled,
                else => .recoverable,
            };
            try session.saveSession(ctx.root, ctx.arena, ctx.root.session_name);
            try j.settle(monitor.first, outcome, 1);
        }
        const review = if (monitor.journal) |j| j.interrupted() and j.reviewRequired() else false;
        const settled = if (result) |_| monitor.phase == .settling else |_| false;
        const report = monitor.watch.report(now(ctx.io), @import("task_health.zig").current(ctx.root));
        display.receipt(ctx.out, report, @import("term.zig").termCols(), settled, review) catch {};
        ctx.out.flush() catch {};
        return result;
    }
};

fn now(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

const Monitor = struct {
    io: Io,
    root: *const @import("agent.zig").Agent,
    mutex: Io.Mutex = .init,
    watch: Watch,
    phase: events.Phase = .preparing,
    retry: ?events.Retry = null,
    journal: ?*receipts.Journal,
    first: usize = 0,

    fn checkpoint(ctx: *anyopaque, names: ?[]const []const u8) anyerror!void {
        const self: *Monitor = @ptrCast(@alignCast(ctx));
        try self.journal.?.checkpoint(names);
    }

    fn observe(ctx: *anyopaque, event: events.Event) void {
        const self: *Monitor = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const at = now(self.io);
        self.watch.last = at;
        switch (event) {
            .retry => |r| {
                self.watch.work.retry(r.detail, r.offline);
                self.retry = r.detail;
                self.phase = if (r.offline) .offline else .retrying;
            },
            .phase => |p| {
                self.phase = p;
                self.retry = null;
            },
            .reclaimed => |bytes| {
                self.watch.reclaimed +|= bytes;
                return;
            },
            .results => |data| {
                if (self.journal) |j| j.staged.stage(data.batch);
                self.watch.work.results(data.calls, data.batch);
                return;
            },
            .response => {
                self.watch.work.response();
                return;
            },
            .activity, .applied => return,
        }
        self.watch.transition(at, self.phase);
        display.active = .{
            .started = self.watch.started,
            .work = self.watch.work,
            .used = self.root.presend_context_tokens,
            .window = self.root.provider.context,
        };
    }

    fn run(self: *Monitor) void {
        var last_report: i64 = 0;
        while (true) {
            self.io.sleep(.fromSeconds(1), .awake) catch return;
            self.mutex.lockUncancelable(self.io);
            const at = now(self.io);
            const phase = self.phase;
            const info = self.watch.snapshot(at, phase, self.retry, false);
            self.mutex.unlock(self.io);
            if (info.idleMs < 15000 or (last_report != 0 and at - last_report < 15000)) continue;
            last_report = at;
            // Tools and their input prompts already have their own chrome.
            if (phase == .tool or phase == .approval) continue;
            if (info.retryRemainingMs != 0) {
                pulse.emitNotice(self.io, "· {s} · retry in {d}s · {d} attempts left", .{ @tagName(phase), (info.retryRemainingMs +| 999) / 1000, info.attemptsLeft });
            } else if (info.state == .stalled and !@import("live_control.zig").snapshot().paused) {
                pulse.emitNotice(self.io, "· {s} · no progress for {d}s · Esc to interrupt and review", .{ @tagName(phase), info.idleMs / 1000 });
            } else pulse.emitNotice(self.io, "· {s} · {d}s elapsed · quiet for {d}s", .{ @tagName(phase), info.elapsedMs / 1000, info.idleMs / 1000 });
        }
    }
};
