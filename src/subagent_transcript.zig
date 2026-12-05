//! Subagent transcripts (#441): each subagent's history, appended with the
//! same writer as the root session's, to
//! `.graff/sessions/<root>.sub/<subagent-id>.transcript.jsonl` plus its index.
//!
//! WRITE-ONLY. Nothing reads these back into a conversation: a subagent's
//! history is still never restored from them (retained workers keep their own
//! checkpoint, subagent_retained.zig, untouched here). They exist so a
//! delegated run's exact tool output and reasoning stay greppable after the
//! child — and its in-memory history — is gone.
//!
//! LIFECYCLE. The `<root>.sub` directory belongs to the root session: the
//! AI-title rename carries it to the new name (session_transcript.rename, under
//! this module's lock so no child writes mid-move), and when the root session
//! is deleted the sweep archives it with the root's transcript. Spills stay
//! off for subagents (tool_spill.sessionFor), as before.
//!
//! IDENTITY. A child is keyed by its `sa-NNN-<hash>` id. A retained worker
//! resumed later reuses its id and so continues its own file; the writer's
//! digest multiset keeps a resumed history from being appended twice.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Agent = @import("agent.zig").Agent;
const session_index = @import("session_index.zig");
const tool_spill = @import("tool_spill.zig");
const files = @import("transcript_files.zig");
const transcript_writer = @import("transcript_writer.zig");

const state_gpa = std.heap.page_allocator;

const Entry = struct {
    agent: *const Agent,
    base: Io.Dir,
    root_buf: [256]u8 = undefined,
    root_len: usize = 0,
    writer: transcript_writer.Writer = .{},

    fn root(self: *const Entry) []const u8 {
        return self.root_buf[0..self.root_len];
    }
};

// One lock for every child: writes are one per tool batch, so contention is
// negligible, and it is what lets the rename move `<root>.sub` safely.
var mutex: Io.Mutex = .init;
var entries: std.ArrayListUnmanaged(*Entry) = .empty;

/// `.graff/sessions/<root>.sub`.
pub fn subDir(arena: Allocator, root_session: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ session_index.sessions_dir, root_session, files.sub_suffix });
}

/// The transcript path of subagent `id` under `root_session`. Pure.
pub fn transcriptPath(arena: Allocator, root_session: []const u8, id: []const u8) ![]const u8 {
    return files.path(arena, try subDir(arena, root_session), .{ .owner = id });
}

/// Start recording `agent`, a subagent of the durable session `root_session`.
/// A name that cannot be a file, or no root session, records nothing.
pub fn begin(agent: *const Agent, base: Io.Dir, root_session: []const u8, id: []const u8) void {
    if (!agent.sub) return;
    if (!tool_spill.safeName(root_session) or !tool_spill.safeName(id)) return;
    if (root_session.len > 256) return;
    const io = agent.io;
    var scratch = std.heap.ArenaAllocator.init(state_gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const dir = subDir(arena, root_session) catch return;
    const e = state_gpa.create(Entry) catch return;
    e.* = .{ .agent = agent, .base = base };
    @memcpy(e.root_buf[0..root_session.len], root_session);
    e.root_len = root_session.len;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    e.writer.attach(io, base, arena, dir, id);
    if (!e.writer.isAttached(dir, id) or find(agent) != null) {
        e.writer.detach();
        state_gpa.destroy(e);
        return;
    }
    if (e.writer.attachProblem()) |what| if (agent.tracer) |tr| tr.note("transcript", what);
    entries.append(state_gpa, e) catch {
        e.writer.detach();
        state_gpa.destroy(e);
    };
}

/// Append what `agent` has added since the last call. A no-op for any agent
/// `begin` did not register (title, recap and other internal sub agents).
pub fn record(agent: *const Agent) void {
    const io = agent.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const e = find(agent) orelse return;
    write(e);
}

/// The final append, then forget `agent`. Safe for an unregistered agent.
pub fn end(agent: *const Agent) void {
    const io = agent.io;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (entries.items, 0..) |e, i| {
        if (e.agent != agent) continue;
        write(e);
        _ = entries.swapRemove(i);
        e.writer.detach();
        state_gpa.destroy(e);
        return;
    }
}

fn write(e: *Entry) void {
    var scratch = std.heap.ArenaAllocator.init(state_gpa);
    defer scratch.deinit();
    const agent = e.agent;
    e.writer.record(agent.io, e.base, scratch.allocator(), agent.messages.items, .{
        .model = agent.provider.model,
        .cwd_abs = agent.agent_cwd, // a child in its own worktree stamps that checkout's HEAD
    });
}

fn find(agent: *const Agent) ?*Entry {
    for (entries.items) |e| if (e.agent == agent) return e;
    return null;
}

/// Held by session_transcript.rename around moving `<old>.sub`, so no child
/// appends into a directory that is being renamed.
pub fn lock(io: Io) void {
    mutex.lockUncancelable(io);
}

pub fn unlock(io: Io) void {
    mutex.unlock(io);
}

/// After the root's rename (caller holds `lock`): running children keep
/// writing, now under `<new>.sub`, with their state intact.
pub fn retargetRootLocked(arena: Allocator, old: []const u8, new: []const u8) void {
    if (new.len > 256) return;
    const dir = subDir(arena, new) catch return;
    for (entries.items) |e| {
        if (!std.mem.eql(u8, e.root(), old)) continue;
        const id = arena.dupe(u8, e.writer.owner()) catch continue; // retarget copies over the buffer it reads
        if (!e.writer.retarget(dir, id)) continue;
        @memcpy(e.root_buf[0..new.len], new);
        e.root_len = new.len;
    }
}

/// How many children are being recorded (tests).
pub fn activeCount() usize {
    return entries.items.len;
}
