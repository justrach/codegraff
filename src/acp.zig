//! ACP (Agent Client Protocol) AGENT mode — `graff acp` (#375, "ACP first").
//!
//! ACP is Zed's editor↔agent protocol: JSON-RPC 2.0 over stdio, one message
//! per line. The editor is the CLIENT, graff is the AGENT.
//!
//! Mid-turn, --json events become `session/update` notifications (thought,
//! text, tool_call / tool_call_update) so a client can render tools from the
//! first call. A stub turn that emits no events still writes one final
//! agent_message_chunk (the v0 contract the unit tests pin).
//!
//! stdout discipline: `isAcpSubcommand` flips `json_mode` during flag parse
//! so startup banners never hit stdout. `root.out` is the translating sink
//! only for the duration of a prompt; `g_out` is the same writer so pool-
//! thread subagent tool rows translate too. Between prompts both are null.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const args = @import("args.zig");
const main_mod = @import("main.zig");
const agent_mod = @import("agent.zig");
const provider_mod = @import("provider.zig");
const providers = @import("providers.zig");
const messages_mod = @import("messages.zig");
const session = @import("session.zig");
const telemetry = @import("telemetry.zig");
const util = @import("util.zig");
const proto = @import("acp_protocol.zig");
const engine = @import("acp_engine.zig");
const stream = @import("acp_stream.zig");
const playbook_glue = @import("playbook_glue.zig");
const command_catalog = @import("command_catalog.zig");
const vision = @import("vision.zig");
const vision_queue = @import("vision_queue.zig");
pub const protocol_version = proto.protocol_version;
pub const err_method_not_found = proto.err_method_not_found;
pub const err_internal = proto.err_internal;
pub const Request = proto.Request;
pub const parseRequest = proto.parseRequest;
pub const negotiateVersion = proto.negotiateVersion;
pub const flattenPrompt = proto.flattenPrompt;
pub const writeResult = proto.writeResult;
pub const writeError = proto.writeError;
pub const writeSessionUpdate = proto.writeSessionUpdate;
pub const TurnFn = engine.TurnFn;
pub const Dispatch = engine.Dispatch;

pub fn isAcpSubcommand(positional: []const u8) bool {
    if (!std.mem.eql(u8, positional, "acp")) return false;
    main_mod.json_mode = true;
    return true;
}

/// A slash command typed in a client runs the same handler the REPL runs,
/// so the menu the agent advertises is not a menu of things that then get
/// sent to the model as prose. A command-shaped `/word` outside the catalog
/// gets the terminal's own refusal + nearest spelling (#1275), not a model
/// turn; paths and prose return null and stay ordinary prompts. Pickers here
/// find no TTY and fall back to printing their list.
fn liveSlash(ctx: *anyopaque, arena: Allocator, text: []const u8) anyerror!?[]const u8 {
    if (@import("review.zig").promptFromLine(text) != null or @import("repl_glue.zig").goalPromptFromLine(std.mem.trim(u8, text, " \t\r\n")) != null) return null;
    if (@import("slash_turns.zig").startsTurn(text)) return null; // /issue, /swarm
    const live: *LiveTurn = @ptrCast(@alignCast(ctx));
    var aw: Io.Writer.Allocating = .init(arena);
    // /never is the playbook's own, and handleCommand does not know it.
    if (playbook_glue.isCommand(text)) {
        _ = try playbook_glue.command(live.root, live.root.arena, text, &aw.writer);
        session.saveSession(live.root, live.root.arena, live.root.session_name) catch {};
        return try engine.stripSgr(arena, aw.writer.buffered());
    }
    if (command_catalog.match(text) == null and command_catalog.commandWord(text) == null) return null;
    // /compact reports compaction_update like an automatic one.
    var lock: Io.Mutex = .init;
    var compaction: @import("acp_compaction.zig").Sink = .{ .out = live.out, .output_lock = &lock, .io = live.root.io, .session_id = live.session_id };
    @import("acp_compaction.zig").install(&compaction);
    defer @import("acp_compaction.zig").uninstall();
    try main_mod.handleCommand(live.root, live.keys, live.root.arena, std.mem.trim(u8, text, " \t\r\n"), &aw.writer);
    session.saveSession(live.root, live.root.arena, live.root.session_name) catch {};
    return try engine.stripSgr(arena, aw.writer.buffered());
}

fn liveAfter(ctx: *anyopaque, _: Allocator, text: []const u8, prompt: ?std.json.Value) void {
    const live: *LiveTurn = @ptrCast(@alignCast(ctx));
    if (if (live.dispatch) |d| d.commands else true)
        _ = playbook_glue.applyUserOverride(live.root, live.root.arena, text);
    // ACP image blocks join the next model request (promptCapabilities.image).
    _ = @import("acp_images.zig").stage(live.root, prompt);
}

/// Per-turn context meter: the live occupancy estimate against the model's
/// wall, so the client can render remaining context without reading history.
fn liveMeter(ctx: *anyopaque) engine.Meter {
    const live: *LiveTurn = @ptrCast(@alignCast(ctx));
    const root = live.root;
    return .{
        .used = root.effectiveContextTokens(),
        .window = root.provider.context,
        .compact_at = root.provider.compactAt(),
        .cost_usd = @import("acp_context_meter.zig").knownCostUsd(root.io),
        .savings = @import("context_savings.zig").snap(root.io),
    };
}

/// The ACP user message: GUI `@[image]` attachments become native vision
/// blocks — the same promotion mainloop and the REPL do — instead of the
/// pixels never leaving the client and the model reading literal marker text.
fn userMessage(arena: Allocator, root: *agent_mod.Agent, text: []const u8) !Value {
    vision.stageGuiImageAttachment(root, text);
    return vision_queue.consumePromptImages(arena, root, text);
}

/// `graff/models` (vendor extension, dispatched through `engine.Dispatch.extra`):
/// the same catalog + credential view the REPL `/models` table prints, so an
/// ACP client can offer only the models this install can actually reach.
/// Rows come back in election order (plan, then local, credits, api).
pub fn liveModels(ctx: *anyopaque, arena: Allocator, w: *Io.Writer, req: proto.Request) anyerror!bool {
    const control = @import("live_control.zig");
    if (control.isControl(req.method)) {
        const live: *LiveTurn = @ptrCast(@alignCast(ctx));
        const sid = if (live.dispatch) |d| d.session_id else null;
        try control.rpc(w, req, sid, false, null);
        return true;
    }
    return @import("acp_models_rpc.zig").liveModels(ctx, arena, w, req);
}

pub fn handleLine(d: *Dispatch, arena: Allocator, w: *Io.Writer, line: []const u8) !void {
    engine.implementation_version = main_mod.harness_version;
    engine.on_cancel = LiveTurn.signalCancel;
    engine.extra_cancelled = LiveTurn.cancelled;
    return engine.handleLine(d, arena, w, line);
}

const LiveTurn = @import("acp_live_turn.zig").LiveTurn;

var acp_inbox_nudge: ?*@import("acp_inbox.zig").Inbox = null;

fn nudgeAcp() void {
    if (acp_inbox_nudge) |inbox| inbox.nudge();
}

pub fn runAcpCommand(gpa: Allocator, io: Io, environ_map: anytype, root: *agent_mod.Agent, keys: *provider_mod.Keys, client: *std.http.Client, in: *Io.Reader, out: *Io.Writer, arena: Allocator, flags: args.Flags) !bool {
    if (!(flags.positionals.items.len > 0 and std.mem.eql(u8, flags.positionals.items[0], "acp"))) return false;
    _ = client;
    // ADR 0375: no terminal (no line prompt, stdout paint or yield), but not
    // "nobody to ask": the bridge below answers the root's approval gate, so
    // the system prompt does not carry `unattended_note`.
    main_mod.unattended = true;
    // GUI is an interactive root (ADR 0154): park long shells and resume on exit.
    @import("subagent_interactive.zig").configure(true);
    defer @import("subagent_interactive.zig").configure(false);
    root.in = null;
    root.out = null; // not stream_quiet: that forces SSE and misses resume cache
    main_mod.g_out = null;
    @import("job_orphan_preview.zig").start(io); // #941: previews whose session is gone
    engine.implementation_version = main_mod.harness_version;
    engine.cancel_flag.store(false, .release);
    engine.on_cancel = LiveTurn.signalCancel;
    var transport_lock: Io.Mutex = .init;
    var framed: @import("acp_line_writer.zig").LineWriter = undefined;
    framed.init(io, out, &transport_lock);
    defer framed.deinit();
    const wire = &framed.writer;
    const activity = @import("acp_v2_activity.zig");
    activity.install(io, out, &transport_lock);
    defer activity.uninstall(io);
    var permission_framed: @import("acp_line_writer.zig").LineWriter = undefined;
    permission_framed.init(io, out, &transport_lock);
    defer permission_framed.deinit();
    var permission_bridge: @import("acp_permission.zig").Bridge = .{ .io = io, .out = &permission_framed.writer };
    const previous_permission = root.permission;
    root.permission = permission_bridge.handler();
    defer root.permission = previous_permission;
    // The stdin pump owns its own staging buffer for immediate control replies.
    var control_framed: @import("acp_line_writer.zig").LineWriter = undefined;
    control_framed.init(io, out, &transport_lock);
    defer control_framed.deinit();
    var inbox: @import("acp_inbox.zig").Inbox = .{ .gpa = gpa, .io = io, .reader = in, .permission = &permission_bridge, .control_out = &control_framed.writer };
    try inbox.start();
    defer inbox.deinit();
    acp_inbox_nudge = &inbox;
    const prev_queued = @import("job_notify.zig").on_queued;
    @import("job_notify.zig").on_queued = nudgeAcp;
    defer {
        @import("job_notify.zig").on_queued = prev_queued;
        acp_inbox_nudge = null;
    }
    @import("acp_ask.zig").attach(io, gpa);
    defer @import("acp_ask.zig").detach();
    var live: LiveTurn = .{ .root = root, .keys = keys, .out = wire, .inbox = &inbox, .model_override = if (flags.model_flag != null) root.provider else null };
    var d: Dispatch = .{
        .turn = LiveTurn.run,
        .error_message = LiveTurn.errorMessage,
        .cancel_info = LiveTurn.cancelInfo,
        .error_recovery = LiveTurn.errorRecovery,
        .error_detail = LiveTurn.errorDetail,
        .ctx = &live,
        .seed = @bitCast(util.unixMs(io)),
        .slash = liveSlash,
        .after_user = liveAfter,
        .bind_session = LiveTurn.bindSession,
        .meter = liveMeter,
        .extra = liveModels,
        .before_prompt = @import("acp_lifecycle.zig").admit,
        .claim_prompt = @import("acp_receipts.zig").claimPrompt,
        .mcp_servers = @import("acp_mcp_servers.zig").attach,
        .workspace = .{ .gpa = gpa, .io = io },
        .draft_subagents_enabled = std.mem.eql(u8, environ_map.get("GRAFF_ACP_DRAFT_SUBAGENTS") orelse "", "1"),
    };
    @import("acp_session_load.zig").configure(&d, &live);
    var background_state: @import("acp_subagent_live.zig").BackgroundState = .{
        .out = out,
        .output_lock = &transport_lock,
    };
    @import("acp_subagent_live.zig").installBackground(io, &background_state);
    defer @import("acp_subagent_live.zig").uninstallBackground(io);
    var line_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer line_arena_state.deinit();
    var handshake: @import("acp_handshake_log.zig").Log = .{ .process_started = @import("startup_timing.zig").g_started };
    var replay_buf: [256]u8 = undefined;
    var replay_sink: Io.Writer.Discarding = .init(&replay_buf);
    while (true) {
        defer @import("agent_request_scratch.zig").reset(&line_arena_state);
        const line_arena = line_arena_state.allocator();
        // An `initialize` answered during boot runs through the same handler
        // first, its response discarded, so `d` and the latches match (acp_early.zig).
        const replay = @import("acp_early.zig").loopStart();
        const event: @import("acp_inbox.zig").Inbox.Event = if (replay) |line| .{ .line = line } else (inbox.wait(line_arena) catch break) orelse break;
        switch (event) {
            .tick => @import("acp_idle.zig").maybeWake(&d, line_arena, wire, io, root.session_name) catch |err| {
                std.debug.print("acp: idle wake failed: {t}\n", .{err});
            },
            .line => |line| {
                defer if (live.lifecycle) |turn| {
                    turn.deinit();
                    live.lifecycle = null;
                    d.admitted_id = null;
                };
                const phase = handshake.before(io, line); // #1837
                handleLine(&d, line_arena, if (replay != null) &replay_sink.writer else wire, line) catch |err| {
                    std.debug.print("acp: dispatch failed: {t}\n", .{err});
                    break;
                };
                handshake.after(io, phase);
                @import("acp_subagent_live.zig").configureBackground(io, d.session_id orelse "", d.background_subagents);
                @import("acp_idle.zig").startupEffortNotice(&d, root, wire) catch break;
                @import("background_wait.zig").writeAcpWaiting(io, wire, d.session_id orelse "", root.session_name);
            },
        }
        wire.flush() catch break;
    }
    session.saveSession(root, arena, root.session_name) catch {};
    root.md_buf.deinit(gpa);
    root.md_word.deinit(gpa);
    for (root.md_table.items) |r| gpa.free(r);
    root.md_table.deinit(gpa);
    root.tools_used.deinit(gpa);
    return true;
}

const testing = std.testing;

fn echoTurn(ctx: *anyopaque, arena: Allocator, text: []const u8) anyerror![]const u8 {
    _ = ctx;
    return std.fmt.allocPrint(arena, "echo:{s}", .{text});
}

test "userMessage sends a Codex GPT-6 Sol GUI attachment as a native vision block" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    var root: agent_mod.Agent = .{
        .gpa = testing.allocator,
        .arena = a,
        .io = testing.io,
        .client = undefined,
        .provider = .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-6-sol", .context = 100_000 },
        .messages = std.json.Array.init(a),
        .sub = false,
        .label = "test",
        .out = null,
    };

    // Non-image @[path] stays literal text: the agent opens it with its tools.
    const txt = try userMessage(a, &root, "read @[build.zig] please");
    try testing.expect(txt.object.get("content").? == .string);
    try testing.expectEqualStrings("read @[build.zig] please", txt.object.get("content").?.string);

    // An image path becomes text + input_image blocks.
    const img = try userMessage(a, &root, "look @[docs/images/harness-chat-dark.png]");
    const content = img.object.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 2), content.len);
    try testing.expectEqualStrings("input_image", content[1].object.get("type").?.string);
    try testing.expect(std.mem.indexOf(u8, content[1].object.get("image_url").?.string, "data:image/") != null);

    // The attachment is a vision block. ADR 0397 opens an image in a system
    // temp directory. The test scratch dir is the repo cache on CI, so the
    // image goes in /tmp. A non-image beside it stays confined (#1865).
    if (@import("builtin").os.tag == .windows) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "worktree", .default_dir);
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x00\x00\x00\x00\x3a\x7e\x9b\x55\x00\x00\x00\x0aIDATx\x9c\x63\x60\x00\x00\x00\x02\x00\x01\x48\xaf\xa4\x71\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    var nonce: [8]u8 = undefined;
    testing.io.random(&nonce);
    const path = try std.fmt.allocPrint(a, "/tmp/graff-acp-attach-{s}.png", .{std.fmt.bytesToHex(nonce, .lower)});
    const notes = try std.fmt.allocPrint(a, "/tmp/graff-acp-attach-{s}.txt", .{std.fmt.bytesToHex(nonce, .lower)});
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = png });
    defer Io.Dir.cwd().deleteFile(testing.io, path) catch {};
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = notes, .data = "secret" });
    defer Io.Dir.cwd().deleteFile(testing.io, notes) catch {};
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const parent = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const worktree = try std.fs.path.join(a, &.{ parent, "worktree" });
    root.agent_cwd = worktree;
    const prompt = try std.fmt.allocPrint(a, "what is this?\n\nAttached images (local files — open them to view):\n- {s}", .{path});
    const upload = (try userMessage(a, &root, prompt)).object.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 2), upload.len);
    try testing.expectEqualStrings("what is this?", upload[0].object.get("text").?.string);
    try testing.expectEqualStrings("input_image", upload[1].object.get("type").?.string);
    var reg = @import("mcp.zig").Registry.empty(testing.allocator, testing.io);
    defer reg.deinit();
    var client: std.http.Client = undefined;
    var ctx = @import("edit_verify.zig").testCtx(&client);
    ctx.agent_cwd = worktree;
    ctx.registry = &reg;
    ctx.provider = root.provider;
    try testing.expect(@import("temp_image_read.zig").isAllowedRead(testing.io, path));
    var read_args: std.json.ObjectMap = .empty;
    try read_args.put(a, "path", .{ .string = path });
    const read = @import("exec.zig").execTool(ctx, .{ .id = "external-upload", .name = "read_file", .input = .{ .object = read_args } });
    defer testing.allocator.free(read.text);
    try testing.expect(!read.is_error);
    try testing.expect(std.mem.indexOf(u8, read.text, "[image:") != null);
    var notes_args: std.json.ObjectMap = .empty;
    try notes_args.put(a, "path", .{ .string = notes });
    const refused = @import("exec.zig").execTool(ctx, .{ .id = "external-notes", .name = "read_file", .input = .{ .object = notes_args } });
    defer testing.allocator.free(refused.text);
    try testing.expect(refused.is_error);
    try testing.expect(std.mem.indexOf(u8, refused.text, "outside the working directory") != null);
}

fn budgetTurn(ctx: *anyopaque, arena: Allocator, text: []const u8) anyerror![]const u8 {
    _ = ctx;
    _ = arena;
    _ = text;
    return error.RunBudgetExhausted;
}

fn failTurn(ctx: *anyopaque, arena: Allocator, text: []const u8) anyerror![]const u8 {
    _ = ctx;
    _ = arena;
    _ = text;
    return error.ApiError;
}

test "parseRequest: requests, notifications, and lines that are not ours" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    const req = parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"initialize\",\"params\":{\"protocolVersion\":3}}").?;
    try testing.expectEqualStrings("initialize", req.method);
    try testing.expectEqual(@as(i64, 7), req.id.?.integer);
    try testing.expectEqual(@as(i64, 3), req.params.?.object.get("protocolVersion").?.integer);

    const str_id = parseRequest(a, "{\"id\":\"a1\",\"method\":\"session/new\"}").?;
    try testing.expectEqualStrings("a1", str_id.id.?.string);

    try testing.expect(parseRequest(a, "{\"method\":\"session/cancel\"}").?.id == null);
    try testing.expect(parseRequest(a, "{\"id\":null,\"method\":\"x\"}").?.id == null);

    try testing.expect(parseRequest(a, "   \r\n") == null);
    try testing.expect(parseRequest(a, "{not json") == null);
    try testing.expect(parseRequest(a, "[1,2]") == null);
    try testing.expect(parseRequest(a, "{\"id\":1,\"result\":{}}") == null);
}

test "negotiateVersion returns the supported ACP v1 protocol" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const parse = struct {
        fn f(alloc: Allocator, json: []const u8) Value {
            return std.json.parseFromSliceLeaky(Value, alloc, json, .{}) catch unreachable;
        }
    }.f;
    try testing.expectEqual(@as(i64, 1), negotiateVersion(parse(a, "{\"protocolVersion\":5}")));
    try testing.expectEqual(@as(i64, 1), negotiateVersion(parse(a, "{\"protocolVersion\":0}")));
    try testing.expectEqual(@as(i64, 1), negotiateVersion(parse(a, "{\"protocolVersion\":1}")));
    try testing.expectEqual(@as(i64, 1), negotiateVersion(parse(a, "{}")));
    try testing.expectEqual(@as(i64, 1), negotiateVersion(parse(a, "{\"protocolVersion\":\"1\"}")));
    try testing.expectEqual(@as(i64, 1), negotiateVersion(null));
}

test "flattenPrompt: text blocks join, resource_links contribute their uri" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const parse = struct {
        fn f(alloc: Allocator, json: []const u8) Value {
            return std.json.parseFromSliceLeaky(Value, alloc, json, .{}) catch unreachable;
        }
    }.f;

    try testing.expectEqualStrings("hi", try flattenPrompt(a, parse(a, "[{\"type\":\"text\",\"text\":\"hi\"}]")));
    try testing.expectEqualStrings(
        "look at\nfile:///tmp/a.zig",
        try flattenPrompt(a, parse(a, "[{\"type\":\"text\",\"text\":\"look at\"},{\"type\":\"resource_link\",\"uri\":\"file:///tmp/a.zig\",\"name\":\"a.zig\"}]")),
    );
    try testing.expectEqualStrings("a.zig", try flattenPrompt(a, parse(a, "[{\"type\":\"resource_link\",\"name\":\"a.zig\"}]")));
    try testing.expectEqualStrings("x", try flattenPrompt(a, parse(a, "[{\"type\":\"text\",\"text\":\"\"},{\"type\":\"image\"},{\"type\":\"text\",\"text\":\"x\"}]")));
    try testing.expectEqualStrings("", try flattenPrompt(a, parse(a, "[]")));
    try testing.expectEqualStrings("", try flattenPrompt(a, null));
    try testing.expectEqualStrings("bare", try flattenPrompt(a, parse(a, "\"bare\"")));
}

test "writers compose valid, newline-framed JSON-RPC envelopes" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var buf: [1024]u8 = undefined;

    var w: Io.Writer = .fixed(&buf);
    try writeResult(&w, .{ .integer = 4 }, .{ .stopReason = "end_turn" });
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"stopReason\":\"end_turn\"}}\n", w.buffered());

    w = .fixed(&buf);
    try writeResult(&w, .{ .string = "x1" }, .{ .sessionId = "s" });
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"x1\",\"result\":{\"sessionId\":\"s\"}}\n", w.buffered());

    w = .fixed(&buf);
    try writeError(&w, .{ .integer = 9 }, err_method_not_found, "method not found: nope");
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32601,\"message\":\"method not found: nope\"}}\n", w.buffered());

    w = .fixed(&buf);
    try writeSessionUpdate(&w, "sess-1", "line\"one\"\nline two");
    const update = w.buffered();
    try testing.expect(std.mem.indexOf(u8, update, "\"id\"") == null);
    try testing.expectEqual(@as(usize, update.len - 1), std.mem.indexOfScalar(u8, update, '\n').?);
    const reparsed = std.json.parseFromSliceLeaky(Value, a, update, .{}) catch unreachable;
    try testing.expectEqualStrings("session/update", reparsed.object.get("method").?.string);
    const params = reparsed.object.get("params").?.object;
    try testing.expectEqualStrings("sess-1", params.get("sessionId").?.string);
    const upd = params.get("update").?.object;
    try testing.expectEqualStrings("agent_message_chunk", upd.get("sessionUpdate").?.string);
    try testing.expectEqualStrings("text", upd.get("content").?.object.get("type").?.string);
    try testing.expectEqualStrings("line\"one\"\nline two", upd.get("content").?.object.get("text").?.string);
}

test "handleLine: initialize, session/new, then a prompt turn" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var buf: [16384]u8 = undefined; // session/new advertises the whole command catalog
    var w: Io.Writer = .fixed(&buf);
    var d: Dispatch = .{ .turn = echoTurn, .ctx = undefined, .seed = 0xabc };

    try handleLine(&d, a, &w, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":0,\"clientCapabilities\":{\"fs\":{}}}}");
    const init_line = w.buffered();
    try testing.expect(std.mem.indexOf(u8, init_line, "\"protocolVersion\":1") != null);
    try testing.expect(std.mem.indexOf(u8, init_line, "\"embeddedContext\":true") != null);
    try testing.expect(std.mem.indexOf(u8, init_line, "\"name\":\"graff\"") != null);
    const init_response = try std.json.parseFromSliceLeaky(Value, a, std.mem.trim(u8, init_line, "\n"), .{});
    const init_result = init_response.object.get("result").?.object;
    for ([_][]const u8{ "agentInfo", "agentImplementation" }) |field|
        try testing.expectEqualStrings("graff", init_result.get(field).?.object.get("name").?.string);
    try testing.expect(std.mem.indexOf(u8, init_line, "\"loadSession\":false") != null);
    try testing.expect(std.mem.indexOf(u8, init_line, "graff-login") != null);
    try testing.expect(std.mem.indexOf(u8, init_line, "\"type\":\"terminal\"") != null);

    w = .fixed(&buf);
    try handleLine(&d, a, &w, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\"}}");
    var new_lines = std.mem.splitScalar(u8, w.buffered(), '\n');
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"acp-abc-1\"}}", new_lines.next().?);
    const cmds = new_lines.next().?;
    try testing.expect(std.mem.indexOf(u8, cmds, "available_commands_update") != null);
    try testing.expect(std.mem.indexOf(u8, cmds, "\"name\":\"never\"") != null);
    try testing.expectEqualStrings("acp-abc-1", d.session_id.?);

    w = .fixed(&buf);
    try handleLine(&d, a, &w, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"acp-abc-1\",\"prompt\":[{\"type\":\"text\",\"text\":\"ping\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"memory://draft\",\"text\":\"draft contents\"}}]}}");
    var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
    const first = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, first, "\"method\":\"session/update\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "\"text\":\"echo:ping\\nmemory://draft\\ndraft contents\"") != null);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}", lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(lines.next() == null);
}

test "handleLine: a prompt with no sessionId falls back to the live session" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var buf: [16384]u8 = undefined; // session/new advertises the whole command catalog
    var w: Io.Writer = .fixed(&buf);
    var d: Dispatch = .{ .turn = echoTurn, .ctx = undefined, .seed = 1 };
    try handleLine(&d, a, &w, "{\"id\":1,\"method\":\"session/new\"}");
    w = .fixed(&buf);
    try handleLine(&d, a, &w, "{\"id\":2,\"method\":\"session/prompt\",\"params\":{\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}]}}");
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"sessionId\":\"acp-1-1\"") != null);
}

test "handleLine: unknown methods get -32601 and notifications are never answered" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var d: Dispatch = .{ .turn = echoTurn, .ctx = undefined };

    try handleLine(&d, a, &w, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/load\"}");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":-32601,\"message\":\"method not found: session/load\"}}\n",
        w.buffered(),
    );

    w = .fixed(&buf);
    agent_mod.Agent.esc_cancel.store(false, .release);
    try handleLine(&d, a, &w, "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s\"}}");
    try testing.expect(agent_mod.Agent.esc_cancel.load(.acquire));
    agent_mod.Agent.esc_cancel.store(false, .release);
    try handleLine(&d, a, &w, "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\"}");
    try handleLine(&d, a, &w, "");
    try handleLine(&d, a, &w, "{\"jsonrpc\":\"2.0\",\"id\":\"graff-permission-9\",\"result\":{}}");
    try testing.expectEqual(@as(usize, 0), w.buffered().len);
    // ADR 0382: a line that is not JSON-RPC is answered, never dropped.
    try handleLine(&d, a, &w, "{ garbage");
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}\n", w.buffered());
}

test "handleLine: turn failures map to a stopReason or a -32603" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var buf: [1024]u8 = undefined;
    const prompt = "{\"id\":1,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"text\",\"text\":\"go\"}]}}";

    var w: Io.Writer = .fixed(&buf);
    var budget: Dispatch = .{ .turn = budgetTurn, .ctx = undefined };
    try handleLine(&budget, a, &w, prompt);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"stopReason\":\"max_turn_requests\"}}\n", w.buffered());

    w = .fixed(&buf);
    var failing: Dispatch = .{ .turn = failTurn, .ctx = undefined };
    try handleLine(&failing, a, &w, prompt);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"ApiError\"}}\n", w.buffered());
}

test "isAcpSubcommand claims only `acp`, and arms the stdout discipline" {
    const saved = main_mod.json_mode;
    defer main_mod.json_mode = saved;
    main_mod.json_mode = false;
    try testing.expect(!isAcpSubcommand("repl"));
    try testing.expect(!isAcpSubcommand("acpx"));
    try testing.expect(!isAcpSubcommand(""));
    try testing.expect(!main_mod.json_mode);
    try testing.expect(isAcpSubcommand("acp"));
    try testing.expect(main_mod.json_mode);
}

test {
    _ = @import("acp_protocol.zig");
    _ = @import("acp_stream.zig");
    _ = @import("transport_gate.zig");
    _ = @import("acp_mcp_app.zig");
    _ = @import("acp_view_meta.zig");
    _ = @import("acp_tool_terminal.zig");
    _ = @import("model_maker.zig");
}

test "ACP advertises REPL commands except terminal-only checkpoint controls" {
    const catalog = @import("command_catalog.zig").commands;
    const advertised = proto.slashCommands();
    try std.testing.expectEqual(catalog.len - 1, advertised.len);
    var index: usize = 0;
    for (catalog) |command| {
        if (std.mem.eql(u8, command.name, "/checkpoint")) continue;
        try std.testing.expectEqualStrings(command.name[1..], advertised[index].name);
        index += 1;
    }
}
