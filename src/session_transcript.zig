//! #441: the append-only per-session transcript — the history compaction
//! discards, kept and kept greppable.
//!
//! THE FALSE PREMISE THIS CORRECTS. #438 (issue #410) added a prompt line
//! telling the model that the session file preserves what compaction throws
//! away. It does not. `.graff/sessions/<name>.session.json` is a SINGLE JSON
//! object whose `messages` array is rewritten in place: when compact() replaces
//! a hundred turns with one summary, the very next autosave overwrites the file
//! and the pre-compaction history is gone for good. Prime-agent's "grep your
//! own conversation log" property — recovering the exact wording of an error a
//! summary paraphrased — therefore had no graff equivalent. The trace and
//! trajectory JSONLs do not provide it either: they record events for
//! telemetry, not the conversation for recall.
//!
//! WHAT THIS IS. `.graff/sessions/<name>.transcript.jsonl`, one line per
//! message as it FIRST enters history, appended and never rewritten. A line is
//! that message's provider-native JSON verbatim — JSON escapes every control
//! character, so a message is always exactly one line — which makes the file
//! greppable with no tooling and re-readable with no parser state. Compaction
//! cannot touch it: it rewrites `root.messages` in memory, while every line
//! already on disk stays exactly where it was.
//!
//! WHERE IT HOOKS. session.queueSave, the point at which the autosave already
//! observes a new message. The history has ~25 mutation sites (session_writer's
//! own comment counts them); hooking each one is the hand-maintained dirty flag
//! that file rejects for the same reason. Observing the array instead costs one
//! serialization per turn — see `collect`'s fast path.
//!
//! IDENTITY. A message is already transcribed when its serialized bytes digest
//! to a line already written — counted, not positioned. `counts` is a MULTISET
//! of the digests on disk, because a rewrite reorders as well as removes:
//! compact() builds `[handoff summary] ++ recent_messages` with the tail
//! verbatim, so the summary sits at the FRONT of the history while it is the
//! LAST line in the file, and any position-based match re-appends the tail
//! behind it. Counting instead: the tail's digests are already accounted for,
//! only the summary is new. emergencyTrim drops a prefix and the survivors are
//! likewise accounted for; capOversizedToolOutputs edits a message in place,
//! and the transcript simply keeps the PRE-truncation bytes, which is the whole
//! point of it. A genuine repeat is still recorded twice: the second identical
//! "ok" is the history's SECOND, and the file holds only one.
//!
//! The one thing counting gives up, deliberately: a message identical to one
//! whose every copy compaction has already discarded is not written again. Its
//! bytes are in the file verbatim either way, so recall — what this exists for
//! — is unaffected; only exact multiplicity is, and only after a compaction.
//!
//! BOUNDS. A generation is capped at `transcript_writer.cap_bytes`; past it the
//! live file is renamed to the next numbered generation (`.transcript.<N>.jsonl`,
//! 1 = oldest) and nothing is ever dropped or overwritten. The session's
//! transcript is unbounded by design: it is the conversation's own bytes, and
//! the only copy of what compaction discarded. Lifecycle: when the session file
//! is gone, `session_sweep` MOVES the transcript and every generation into
//! `.graff/sessions/archive/` instead of deleting it, and the AI-title rename
//! carries it to the new name (`rename`). Subagents get their own transcripts
//! through subagent_transcript.zig; nothing here ever restores one.
//!
//! INDEX. Beside every generation sits `<name>.transcript[.N].idx.jsonl`, one
//! row per line: position, time, the checkout's HEAD and branch, the model and
//! the trajectory id (transcript_index.zig). It moves with its generation and
//! never changes a byte of the transcript itself.

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const session_index = @import("session_index.zig");
const tool_spill = @import("tool_spill.zig"); // #409: safeName + the shared session sweep
const files = @import("transcript_files.zig");
const transcript_writer = @import("transcript_writer.zig");

pub const transcript_ext = session_index.transcript_ext;

/// `.graff/sessions/<name>.transcript.jsonl`, the live generation. Pure.
/// Forward-slashed on every platform, Windows included — session_index.zig
/// states the invariant and why.
pub fn transcriptPath(arena: Allocator, name: []const u8) ![]const u8 {
    return files.path(arena, session_index.sessions_dir, .{ .owner = name });
}

/// Rotated generation `n` (1 = oldest), just as greppable as the live one.
pub fn generationPath(arena: Allocator, name: []const u8, n: u32) ![]const u8 {
    return files.path(arena, session_index.sessions_dir, .{ .owner = name, .gen = n });
}

/// Every generation of `name` on disk, oldest first, the live file last (also
/// when it does not exist yet). For readers outside the live writer.
pub fn pathsOnDisk(io: Io, dir: Io.Dir, arena: Allocator, name: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (files.generations(io, dir, arena, session_index.sessions_dir, name)) |n| try out.append(arena, try generationPath(arena, name, n));
    try out.append(arena, try transcriptPath(arena, name));
    return out.items;
}

/// The live transcript path for THIS agent, or null when it has none: a
/// subagent, a name that cannot be a file, or a session no save has reached
/// yet. #411's note calls this so it can never cite a file that does not exist.
pub fn activePath(root: *Agent, arena: Allocator) ?[]const u8 {
    if (!attachedTo(root)) return null;
    return g.livePath(arena) catch null;
}

/// The rotated generations behind `activePath`, oldest first (empty when none).
pub fn olderPaths(root: *Agent, arena: Allocator) []const []const u8 {
    if (!attachedTo(root)) return &.{};
    const all = g.allPaths(arena) catch return &.{};
    return all[0 .. all.len - 1];
}

fn attachedTo(root: *Agent) bool {
    if (root.sub or g.total == 0) return false;
    return g.isAttached(session_index.sessions_dir, root.session_name);
}

/// Messages this process has accounted for in the attached transcript.
pub fn lineCount() usize {
    return g.total;
}

/// Lines in the live generation — what `activePath`'s file holds.
pub fn liveLineCount() usize {
    return g.lines;
}

/// The session currently attached. One root agent owns the durable session, so
/// this is process state rather than agent state; it re-attaches whenever the
/// name changes (startup, /resume, /new, /save <other>), except on the rename,
/// which moves the files and keeps the state.
var g: transcript_writer.Writer = .{};
// std.Io owns the synchronization primitives (session_writer.zig's note): the
// save path is the caller's thread, and `serve` can hold more than one session
// in a process.
var mutex: Io.Mutex = .init;

/// Append every message that is not already in this session's transcript.
/// Called from session.queueSave, after the blank-draft and unchanged-session
/// gates, so a transcript exists exactly when a durable session does.
///
/// Never fails a save: every error path is a skip. Serializes into a scratch
/// arena of its own: the turn path's arena lives as long as the process, and a
/// copy of every new message per turn parked there would double what the
/// conversation already costs.
pub fn record(root: *Agent, dir: Io.Dir, name: []const u8) void {
    if (root.sub) return; // subagents: subagent_transcript.zig, never this path
    if (!tool_spill.safeName(name)) return; // never write outside .graff/sessions
    if (root.messages.items.len == 0) return;
    const io = root.io;
    var scratch = std.heap.ArenaAllocator.init(root.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (!g.isAttached(session_index.sessions_dir, name)) {
        // #409's sweep, shared: at the first append as well as the first spill,
        // so a run that never spills still archives what deleted sessions left.
        tool_spill.sweepSessionsOnce(io, dir, arena, name);
        g.attach(io, dir, arena, session_index.sessions_dir, name);
        if (!g.isAttached(session_index.sessions_dir, name)) return;
    }
    g.record(io, dir, arena, root.messages.items, .{ .model = root.provider.model });
}

/// Carry `old`'s transcript — every generation, its index, its subagent
/// directory — to `new`. The AI-title rename calls this before it saves under
/// the new name: without it the new name's transcript would start from what
/// is still in memory, and every line a compaction had already dropped would
/// survive only under the old name, as an orphan for the sweep. Refuses (false)
/// when anything of `new`'s already exists, and then moves nothing.
pub fn rename(io: Io, dir: Io.Dir, arena: Allocator, old: []const u8, new: []const u8) bool {
    if (!tool_spill.safeName(old) or !tool_spill.safeName(new)) return false;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const sd = session_index.sessions_dir;
    // Any file of `new`'s at all, not just one this move would land on: a
    // stray generation 2 under the new name would interleave two histories.
    if (!nameFree(io, dir, arena, new)) return false;
    // `<old>.sub` moves too: hold the subagents' lock so no running child
    // appends into it mid-move, and point those children at the new name.
    const subs = @import("subagent_transcript.zig");
    subs.lock(io);
    defer subs.unlock(io);
    files.moveGroup(io, dir, arena, sd, old, sd, new) catch return false;
    if (g.isAttached(sd, old)) _ = g.retarget(sd, new);
    subs.retargetRootLocked(arena, old, new);
    return true;
}

/// True when nothing of `name`'s transcript group is on disk, so a rename may
/// take the name. A leftover of a deleted session counts as taken.
pub fn nameFree(io: Io, dir: Io.Dir, arena: Allocator, name: []const u8) bool {
    return files.group(io, dir, arena, session_index.sessions_dir, name).len == 0;
}

pub fn resetForTest() void {
    g.detach();
}

/// True when `item` is an assistant message or step that proposes tool calls
/// (`tool_calls` on OpenAI, `tool_use` on Anthropic, `function_call` on
/// Responses/Interactions). Completed turns always append tool results after
/// this item, so a transcript whose final line matches `isAssistantToolCallItem`
/// is an uncommitted mid-turn tool batch (`beforeToolBatch` ran before crash).
pub fn isAssistantToolCallItem(item: Value) bool {
    if (item != .object) return false;
    const obj = item.object;
    if (obj.get("type")) |t| {
        if (t == .string and std.mem.eql(u8, t.string, "function_call")) return true;
    }
    const role = if (obj.get("role")) |r| (if (r == .string) r.string else "") else "";
    if (!std.mem.eql(u8, role, "assistant")) return false;
    if (obj.get("tool_calls")) |tcs| {
        if (tcs == .array and tcs.array.items.len > 0) return true;
    }
    if (obj.get("content")) |content| {
        if (content == .array) {
            for (content.array.items) |blk| {
                if (blk == .object) {
                    const btype = if (blk.object.get("type")) |bt| (if (bt == .string) bt.string else "") else "";
                    if (std.mem.eql(u8, btype, "tool_use")) return true;
                }
            }
        }
    }
    return false;
}

/// Tardigrade `Checkpoint + Suffix == Full Replay` recovery (`atomCheckpoint.qnt`):
/// when `beforeToolBatch` flushed the user prompt + assistant tool-call proposal
/// to `.transcript.jsonl` and the process crashed before `.session.json` was
/// updated, replay the uncommitted suffix onto `msgs` so `history_wire.prepare`
/// can synthesize crash-tail tool results.
pub fn recoverCrashTailFromPath(io: Io, dir: Io.Dir, arena: Allocator, transcript_path: []const u8, msgs: *std.json.Array) void {
    const data = dir.readFileAlloc(io, transcript_path, arena, .limited(transcript_writer.cap_bytes)) catch return;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        lines.append(arena, line) catch return;
    }
    if (lines.items.len == 0) return;

    const last_line = lines.items[lines.items.len - 1];
    const last_val = std.json.parseFromSliceLeaky(Value, arena, last_line, .{ .allocate = .alloc_always }) catch return;
    if (!isAssistantToolCallItem(last_val)) return;

    var suffix_start: usize = 0;
    if (msgs.items.len > 0) {
        const last_saved_text = transcript_writer.serialize(arena, msgs.items[msgs.items.len - 1]) orelse return;
        const anchor_hash = transcript_writer.digest(last_saved_text);
        if (transcript_writer.digest(last_line) == anchor_hash) return; // already in .session.json
        var found: ?usize = null;
        var idx: usize = lines.items.len - 1;
        while (idx > 0) {
            idx -= 1;
            if (transcript_writer.digest(lines.items[idx]) == anchor_hash) {
                found = idx + 1;
                break;
            }
        }
        suffix_start = found orelse return;
    }
    const suffix = lines.items[suffix_start..];
    if (suffix.len == 0 or suffix.len > 32) return;
    for (suffix) |line| {
        const val = std.json.parseFromSliceLeaky(Value, arena, line, .{ .allocate = .alloc_always }) catch return;
        msgs.append(val) catch return;
    }
}

pub fn recoverCrashTailSuffix(io: Io, dir: Io.Dir, arena: Allocator, name: []const u8, msgs: *std.json.Array) void {
    if (!tool_spill.safeName(name)) return;
    const path = transcriptPath(arena, name) catch return;
    recoverCrashTailFromPath(io, dir, arena, path, msgs);
}

// The tests live in session_transcript_tests.zig — the 600-line cap — and are
// reached through test_hooks.zig.
