//! ACP v1 session/load for the live CLI Agent. Only a saved session in the
//! selected workspace can be loaded; session IDs are plain save basenames.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("acp_protocol.zig");
const engine = @import("acp_engine.zig");
const session = @import("session.zig");
const session_index = @import("session_index.zig");
const replay = @import("acp_replay.zig");
const transcript = @import("session_transcript.zig");
const scan = @import("transcript_scan.zig");
const LiveTurn = @import("acp_live_turn.zig").LiveTurn;
const util = @import("util.zig");
const session_version = @import("session_version.zig");
const v2 = @import("acp_v2.zig");
const acp_workspace = @import("acp_workspace.zig");
const workspace_switch = @import("workspace_switch.zig");

const invalid_params: i32 = -32602;
/// Why a load names no save here; ACP answers it with -32002 (ADR 0382).
pub const unknown_text = "Unknown session ID in the selected workspace";

pub fn configure(d: *engine.Dispatch, live: *LiveTurn) void {
    d.load_session = load;
    d.config = @import("acp_config.zig").option;
    d.set_config = @import("acp_config.zig").set;
    d.model_config = @import("acp_model_option.zig").option;
    d.set_model = @import("acp_model_option.zig").set;
    d.orchestrator_config = @import("acp_orchestrator.zig").option;
    d.set_orchestrator = @import("acp_orchestrator.zig").set;
    d.unharnessed_config = @import("acp_unharnessed.zig").option;
    d.set_unharnessed = @import("acp_unharnessed.zig").set;
    d.service_tier_config = @import("acp_service_tier.zig").option;
    d.set_service_tier = @import("acp_service_tier.zig").set;
    d.durable_session_id = if (session.validSessionName(live.root.session_name)) live.root.session_name else null;
    d.durable_name = durableName;
    d.close_session = closeSave;
    live.dispatch = d;
}

/// v1 `session/close`: the closed session's last state is on disk before it
/// stops being active, so `session/load` or `session/resume` can reopen it.
fn closeSave(ctx: *anyopaque) void {
    const live: *LiveTurn = @ptrCast(@alignCast(ctx));
    session.saveSession(live.root, live.root.arena, live.root.session_name) catch {};
}

/// The save turns are written to (`acp_live_turn` saves under `session_name`).
fn durableName(ctx: *anyopaque) ?[]const u8 {
    const live: *LiveTurn = @ptrCast(@alignCast(ctx));
    const name = live.root.session_name;
    return if (session.validSessionName(name)) name else null;
}

fn reject(w: *Io.Writer, req: proto.Request, message: []const u8) !void {
    if (req.id != null) try proto.writeError(w, req.id, invalid_params, message);
}

pub fn replayHistory(arena: Allocator, root: *@import("agent.zig").Agent, w: *Io.Writer, sid: []const u8) !void {
    _ = arena;
    // The provider context can be compacted. The append-only transcript keeps
    // earlier visible turns; a legacy save without one uses current history.
    // #1858: parse the newest two transcript generations in a scoped scratch
    // arena so neither the raw JSONL bytes nor the parsed Value trees stay in
    // `arena`. Older generations stay on disk; replay keeps its old bound.
    var replay_scratch = std.heap.ArenaAllocator.init(root.gpa);
    defer replay_scratch.deinit();
    const scratch = replay_scratch.allocator();
    var retained: std.ArrayList(std.json.Value) = .empty;
    const paths = try transcript.pathsOnDisk(root.io, Io.Dir.cwd(), scratch, sid);
    // Streamed (transcript_scan): a generation of any size is replayed, and a
    // line too long to load is skipped by name in the trace, not silently.
    var skipped: usize = 0;
    for (paths[paths.len -| 2..]) |path| skipped += try replayLines(root.io, scratch, path, &retained);
    if (skipped > 0) if (root.tracer) |tr| tr.note("transcript_replay", "line_too_long");
    try replay.replay(scratch, w, sid, if (retained.items.len > 0) retained.items else root.messages.items);
}

const LineList = struct {
    arena: Allocator,
    lines: std.ArrayList(scan.Line) = .empty,
    fn visit(self: *LineList, line: scan.Line) void {
        if (line.complete and !line.empty) self.lines.append(self.arena, line) catch {};
    }
};

/// Parse each complete line of `path` onto `out`; returns how many were too
/// long to load. A missing generation contributes nothing.
fn replayLines(io: Io, arena: Allocator, path: []const u8, out: *std.ArrayList(std.json.Value)) !usize {
    var list: LineList = .{ .arena = arena };
    _ = scan.scan(io, Io.Dir.cwd(), path, 0, 1, &list, LineList.visit) catch return 0;
    var skipped: usize = 0;
    for (list.lines.items) |line| {
        const raw = scan.readLine(io, Io.Dir.cwd(), std.heap.page_allocator, path, line) catch |err| switch (err) {
            error.LineTooLong => {
                skipped += 1;
                continue;
            },
            else => continue,
        };
        defer std.heap.page_allocator.free(raw);
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .allocate = .alloc_always }) catch continue;
        try out.append(arena, value);
    }
    return skipped;
}

pub fn load(ctx: *anyopaque, arena: Allocator, w: *Io.Writer, req: proto.Request) anyerror!void {
    const live: *LiveTurn = @ptrCast(@alignCast(ctx));
    const d = live.dispatch orelse return reject(w, req, "Session loading is unavailable");
    const params = req.params orelse return reject(w, req, "Invalid session/load parameters");
    if (params != .object) return reject(w, req, "Invalid session/load parameters");
    const sid = util.strFieldObj(params.object, "sessionId") orelse return reject(w, req, "Invalid session ID");
    if (util.strFieldObj(params.object, "cwd") == null) return reject(w, req, "Invalid session workspace");
    if (!session.validSessionName(sid)) return reject(w, req, "Invalid session ID");
    if (v2.on()) if (params.object.get("replayFrom")) |from| {
        if (from != .null and !replayFromStart(params)) return reject(w, req, "Invalid replayFrom cursor");
    };
    const env = d.workspace orelse return reject(w, req, "Session loading is unavailable");
    // The client's cwd becomes the session's; naming the checkout that owns a
    // `-w` or auto-isolated tree keeps that tree (acp_workspace.adopt).
    acp_workspace.adopt(env, arena, params) catch |err| return reject(w, req, acp_workspace.errorText(err));
    const provider = switch (savedHere(live, env, arena, sid)) {
        .provider => |id| id,
        .rejected => |message| {
            // ACP: a load naming no save is "Resource not found" with the ID (ADR 0382).
            if (std.mem.eql(u8, message, unknown_text)) return proto.writeUnknownSession(w, req.id, sid);
            return reject(w, req, message);
        },
    };
    if (v2.on()) if (d.mcp_servers) |attach| attach(d.ctx, arena, req.params) catch {};
    // Flush the outgoing conversation before replacing provider-native state.
    session.saveSession(live.root, arena, live.root.session_name) catch |err| {
        return proto.writeError(w, req.id, engine.err_internal, @errorName(err));
    };
    session.loadSession(live.root, live.keys, live.root.arena, sid) catch |err| {
        return proto.writeError(w, req.id, invalid_params, loadErrorText(arena, err, provider));
    };
    @import("python_repl.zig").resetSession(live.root.io);
    // Same precedence as CLI resume: the host respawns with --model to switch.
    if (live.model_override) |p| @import("session_branch.zig").applyModelOverride(live.root, live.root.arena, p);
    live.root.session_name = try live.root.arena.dupe(u8, sid);
    live.session_id = live.root.session_name;
    d.session_id = live.session_id;
    d.durable_session_id = live.session_id;
    // Peers address this chat by its session id: re-register under the loaded one.
    @import("presence.zig").noteLabelsFrom(live.root.io, live.root.gpa, arena, live.root.session_title, live.root.session_name);
    if (v2.on()) {
        // Prepare the response before emitting the barrier: a rejected setup
        // must not claim that it successfully completed replay.
        const options = engine.configOptions(d, arena) catch |err| return proto.writeError(w, req.id, engine.err_internal, @errorName(err));
        const commands = @import("acp_t3.zig").commands(arena, proto.slashCommands()) catch |err| return proto.writeError(w, req.id, engine.err_internal, @errorName(err));
        const meta = acp_workspace.meta(env, arena);
        const activity = @import("acp_v2_activity.zig");
        try activity.beginResume(live.root.io, live.session_id);
        defer activity.endResume(live.root.io);
        if (replayFromStart(params)) {
            try replayHistory(arena, live.root, w, live.session_id);
            if (req.id != null) try proto.writeNotification(w, "session/update", .{
                .sessionId = live.session_id,
                .update = .{ .sessionUpdate = "replay_complete" },
            });
        }
        if (req.id != null) try activity.resumeStateLocked(w, live.session_id);
        try @import("acp_v2_setup.zig").writeResumeResult(w, req, options, commands, meta);
        return w.flush();
    }
    // v1 `session/resume` restores the same state without replaying it (ADR 0382).
    if (!std.mem.eql(u8, req.method, "session/resume")) try replayHistory(arena, live.root, w, live.session_id);
    d.closed = false;
    const options = engine.configOptions(d, arena) catch |err| return proto.writeError(w, req.id, engine.err_internal, @errorName(err));
    try proto.writeResult(w, req.id, .{ .configOptions = options, ._meta = acp_workspace.meta(env, arena) });
    try proto.writeAvailableCommands(w, live.session_id, try @import("acp_t3.zig").commands(arena, proto.slashCommands()));
}

pub const Saved = union(enum) { provider: []const u8, rejected: []const u8 };

/// A save `sid` in the selected workspace that session/load (and session/fork)
/// may restore, or why not. Names its provider for a credential error.
/// #1858: reads and parses the session file in a scoped scratch arena so the
/// pre-flight check leaves no duplicate copy in `arena`.
pub fn savedHere(live: *LiveTurn, env: acp_workspace.Env, arena: Allocator, sid: []const u8) Saved {
    var check_scratch = std.heap.ArenaAllocator.init(live.root.gpa);
    defer check_scratch.deinit();
    const scratch = check_scratch.allocator();
    // No discovery fallback to the user's home or a sibling checkout. A save
    // with this basename in another workspace is a different conversation.
    // The one exception is this checkout's own `.graff/worktrees/*` (ADR 0202).
    const path = session.sessionPath(scratch, sid) catch return .{ .rejected = "Invalid session ID" };
    const stat = Io.Dir.cwd().statFile(live.root.io, path, .{}) catch blk: {
        if (!acp_workspace.enterSavedTree(env, arena, sid)) return .{ .rejected = unknown_text };
        break :blk Io.Dir.cwd().statFile(live.root.io, path, .{}) catch
            return .{ .rejected = unknown_text };
    };
    const canonical_active = workspace_switch.currentAbs(live.root.io, scratch);
    if (stat.kind != .file) return .{ .rejected = unknown_text };
    @import("session_store.zig").recover(live.root.io, live.root.gpa, .cwd(), path) catch |err|
        return .{ .rejected = loadErrorText(arena, err, "") };
    const bytes = Io.Dir.cwd().readFileAlloc(live.root.io, path, scratch, .limited(session_index.max_session_bytes)) catch |err|
        return .{ .rejected = loadErrorText(arena, if (err == error.StreamTooLong) error.SessionTooLarge else err, "") };
    const unloadable: Saved = .{ .rejected = "Saved session could not be loaded" };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{ .allocate = .alloc_always }) catch return unloadable;
    if (parsed != .object) return unloadable;
    _ = session_version.of(parsed.object) catch |err| return .{ .rejected = loadErrorText(arena, err, "") }; // ADR 0319
    const provider = parsed.object.get("provider") orelse return unloadable;
    const model = parsed.object.get("model") orelse return unloadable;
    const messages = parsed.object.get("messages") orelse return unloadable;
    if (provider != .string or model != .string or messages != .array) return unloadable;
    if (util.strFieldObj(parsed.object, "workspace")) |saved_workspace| {
        const canonical_saved = Io.Dir.cwd().realPathFileAlloc(live.root.io, saved_workspace, scratch) catch saved_workspace;
        if (!session_index.sameWorkspace(canonical_saved, canonical_active))
            return .{ .rejected = "Saved session belongs to another workspace" };
    }
    return .{ .provider = arena.dupe(u8, provider.string) catch return unloadable };
}

/// #1557: the save parsed and its fields are present, so a failure here is
/// rarely an unreadable file. Name the real cause — a missing credential most
/// of all, which the host would otherwise present as lost context.
fn loadErrorText(arena: Allocator, err: anyerror, provider_id: []const u8) []const u8 {
    if (err == error.FileNotFound) return unknown_text;
    if (err == error.SessionTooLarge) return "Saved session is larger than the session read limit and could not be loaded";
    if (err == error.SessionFormatTooNew) return session_version.too_new_text;
    if (err == error.MissingKey and provider_id.len > 0)
        return std.fmt.allocPrint(arena, "Saved session is intact, but its provider \"{s}\" has no credential in this process; run `graff login {s}` or `graff key set {s} <key>`, then load it again", .{ provider_id, provider_id, provider_id }) catch "Saved session is intact, but its provider has no credential in this process";
    return std.fmt.allocPrint(arena, "Saved session could not be loaded ({s})", .{@errorName(err)}) catch "Saved session could not be loaded";
}

test "loadErrorText names a missing credential instead of blaming the save (#1557)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const missing = loadErrorText(a, error.MissingKey, "deepseek");
    try std.testing.expect(std.mem.indexOf(u8, missing, "is intact") != null);
    try std.testing.expect(std.mem.indexOf(u8, missing, "graff login deepseek") != null);
    try std.testing.expect(std.mem.indexOf(u8, missing, "could not be loaded") == null);
    try std.testing.expectEqualStrings("Unknown session ID in the selected workspace", loadErrorText(a, error.FileNotFound, "x"));
    try std.testing.expectEqualStrings("Saved session could not be loaded (BadSession)", loadErrorText(a, error.BadSession, "x"));
    try std.testing.expect(std.mem.indexOf(u8, loadErrorText(a, error.SessionTooLarge, "x"), "read limit") != null);
    try std.testing.expectEqualStrings(session_version.too_new_text, loadErrorText(a, error.SessionFormatTooNew, "x"));
}

pub fn replayFromStart(params: std.json.Value) bool {
    const from = params.object.get("replayFrom") orelse return false;
    if (from != .object) return false;
    return std.mem.eql(u8, util.strFieldObj(from.object, "type") orelse "", "start");
}
