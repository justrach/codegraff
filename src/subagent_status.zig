//! One-line worker notices. Whole fields in priority order; no partial ids,
//! paths or control bytes, even on narrow terminals or at the notice byte cap.
const std = @import("std");
const activity = @import("subagent_activity.zig");
const pulse = @import("tool_pulse.zig");
const subagent = @import("subagent.zig");

/// Piggyback on existing activity publishes, never start a polling task.
/// A long quiet step gets at most one notice until the call count changes.
pub const Notices = struct {
    schedule: pulse.Pulse = .{},
    last_calls: ?usize = null,

    pub fn due(self: *Notices, meta: activity.Meta) bool {
        const p = meta.progress orelse return false;
        if (!std.mem.eql(u8, meta.status, "working") or self.last_calls == p.toolCalls) return false;
        if (!self.schedule.due(p.elapsedMs(meta.updatedAt))) return false;
        self.last_calls = p.toolCalls;
        return true;
    }

    pub fn publish(self: *Notices, io: std.Io, meta: activity.Meta) void {
        if (!@import("subagent_interactive.zig").enabled.load(.acquire) or !pulse.chromeGoesToStdout() or !@import("main.zig").use_color) return;
        if (!self.due(meta)) return;
        var line = Line.init(@import("term.zig").termCols());
        line.progress(meta, meta.updatedAt);
        line.emit(io);
    }
};

pub const Line = struct {
    buf: [160]u8 = undefined,
    len: usize = 0,
    remaining: usize,

    pub fn init(cols: usize) Line {
        return .{ .remaining = cols -| 1 };
    }

    pub fn text(self: *const Line) []const u8 {
        return self.buf[0..self.len];
    }

    fn add(self: *Line, comptime fmt: []const u8, args: anytype) bool {
        const bytes = std.fmt.bufPrint(self.buf[self.len..], fmt, args) catch return false;
        const view = std.unicode.Utf8View.init(bytes) catch return false;
        var iter = view.iterator();
        var cells: usize = 0;
        while (iter.nextCodepoint()) |cp| {
            if (cp < 32 or (cp >= 127 and cp <= 159) or (cp >= 0x2028 and cp <= 0x202e)) return false;
            cells += @import("repl_markdown.zig").codepointWidth(cp);
        }
        if (cells > self.remaining) return false;
        self.remaining -= cells;
        self.len += bytes.len;
        return true;
    }

    fn hint(self: *Line) void {
        _ = self.add(" · /workers", .{});
        if (!self.add(" · send a follow-up to keep working", .{})) _ = self.add(" · follow-up to continue", .{});
    }

    pub fn firstReady(self: *Line) void {
        if (!self.add("Waiting for a worker report", .{})) _ = self.add("Waiting", .{});
        self.hint();
    }

    /// Called under the registry lock. Only the formatted bytes escape it.
    pub fn waiting(self: *Line, jobs: *subagent.AgentJobs, job: *const subagent.AgentJob) void {
        const state: []const u8 = if (job.dependency_failed) "dependency failed" else if (job.admitted) "running" else "queued";
        if (!self.add("Agent {d} · {s}", .{ job.id, state })) {
            _ = self.add("{s}", .{state});
            return;
        }
        if (!job.admitted) {
            for (job.prerequisites) |id| {
                const dep = jobs.find(id) orelse continue;
                if (!dep.done) {
                    _ = self.add(" · needs #{d}", .{id});
                    break;
                }
                if (dep.is_error) {
                    _ = self.add(" · #{d} failed", .{id});
                    break;
                }
            }
        }
        if (job.label.len > 0 and self.remaining >= 24) {
            const reserve: usize = 11; // leave room for the inspector
            self.remaining -= reserve;
            _ = self.add(" · {s}", .{job.label});
            self.remaining += reserve;
        }
        self.hint();
    }

    pub fn progress(self: *Line, meta: activity.Meta, now: i64) void {
        const p = meta.progress orelse return;
        var buf: [32]u8 = undefined;
        const elapsed = pulse.formatElapsed(&buf, meta.elapsedMs(now) orelse return);
        const label = @import("util.zig").utf8Prefix(meta.label, @min(self.remaining / 3, 32));
        const more: []const u8 = if (label.len < meta.label.len) "…" else "";
        if (self.remaining < 24) {
            if (label.len == 0 or !self.add("{s}{s} · {s}", .{ label, more, elapsed }))
                _ = self.add("Agent · {s}", .{elapsed});
            return;
        }
        if (label.len == 0 or !self.add("{s}{s} · {s} {s}", .{ label, more, meta.status, elapsed })) {
            if (!self.add("Agent · {s} {s}", .{ meta.status, elapsed })) return;
        }
        _ = self.add(" · {d} tool call{s}", .{ p.toolCalls, if (p.toolCalls == 1) "" else "s" });
        if (p.lastTool) |tool| {
            if (self.add(" · last {s}", .{tool})) {
                if (p.lastPath) |path| _ = self.add(" {s}", .{path});
            }
        }
        _ = self.add(" · /workers", .{});
    }

    pub fn emit(self: *const Line, io: std.Io) void {
        if (self.len > 0) pulse.emitNotice(io, "{s}", .{self.text()});
    }
};
