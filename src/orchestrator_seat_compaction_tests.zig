//! #1906: an automatic planner/executor round trip must not undo a
//! compaction and redo it on every later turn. Two seats on one scripted
//! local Responses backend; the executor phase runs the real turn loop
//! (pre-send gate, compaction, request), so the compaction route, the seat
//! switch back and the next hand-off are all the engine's own.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const main_mod = @import("main.zig");
const Agent = @import("agent.zig").Agent;
const Keys = @import("provider.zig").Keys;
const provider_mod = @import("provider.zig");
const orchestrator = @import("orchestrator_mode.zig");
const orchestrator_turn = @import("orchestrator_turn.zig");
const orch = @import("orchestration_policy.zig");
const orch_rows = @import("orchestration_rows.zig");
const named_work = @import("named_work.zig");
const server_compact = @import("agent_server_compact.zig");
const compaction_window = @import("compaction_window.zig");
const prompts = @import("prompts.zig");
const testAgentFor = @import("agent_request_body_responses.zig").testAgentFor;

const task = "Refactor src/foo.zig and src/bar.zig to add timeout support and run zig build test";
pub const blob_prefix = "seat-blob:";
pub const stop_line = "SEAT-TEST-STOP";

pub const Saved = struct {
    mode: orchestrator.Mode,
    phase: orchestrator.Phase,
    handoff: bool,
    plan: ?[]const u8,
    reason: ?[]const u8,
    plan_mode: bool,
    arms: []const orch.ArmObs,
    pct: ?u8,
    server: ?bool,
    ws: bool,
    json: bool,
    compacted: bool,

    pub fn save() Saved {
        return .{
            .mode = orchestrator.g_mode,
            .phase = orchestrator.g_phase,
            .handoff = orchestrator.handoff_active,
            .plan = orchestrator.g_handoff_plan,
            .reason = orchestrator.g_replan_reason,
            .plan_mode = main_mod.plan_mode,
            .arms = orch.g_arms,
            .pct = provider_mod.g_compact_pct_override,
            .server = server_compact.g_server_compact_override,
            .ws = main_mod.g_codex_ws,
            .json = main_mod.json_mode,
            .compacted = prompts.g_session_compacted,
        };
    }

    pub fn restore(self: Saved) void {
        orchestrator.g_mode = self.mode;
        orchestrator.g_phase = self.phase;
        orchestrator.handoff_active = self.handoff;
        orchestrator.g_handoff_plan = self.plan;
        orchestrator.g_replan_reason = self.reason;
        main_mod.plan_mode = self.plan_mode;
        orch.g_arms = self.arms;
        provider_mod.g_compact_pct_override = self.pct;
        server_compact.g_server_compact_override = self.server;
        main_mod.g_codex_ws = self.ws;
        main_mod.json_mode = self.json;
        // A real compaction arms the process-wide transcript line (in this
        // test's arena) and the note store; disarm both for later tests.
        prompts.g_session_compacted = self.compacted;
        prompts.armSessionTranscript(std.testing.allocator, "", .{}, false);
        prompts.armCompactNotes(""); // #391's store is a process global
        orch_rows.clearPending();
    }
};

/// What the scripted backend saw. Written by the server task, read after
/// each turn has returned (every request is answered before that).
const Seen = struct {
    compact_posts: usize = 0,
    turn_posts: usize = 0,
    no_tools_posts: usize = 0,
    directive_posts: usize = 0,
    foreign_blob: bool = false,
    max_turn_body: usize = 0,
    round_first_body: [2]usize = .{ 0, 0 },
    /// Opaque items minted per round, standalone or in-stream.
    round_mints: [2]usize = .{ 0, 0 },
    round: usize = 0,
    /// Usage the next turn reply reports, once: the provider's own count of a
    /// window that has grown near its wall.
    usage_once: usize = 0,
    /// When set, reports this exact input_tokens instead of body.len / 4.
    usage_exact: ?usize = null,

    fn mints(self: *const Seen) usize {
        return self.round_mints[0] + self.round_mints[1];
    }
};

/// The in-stream directive's threshold, when the body carries one.
pub fn directiveThreshold(body: []const u8) ?usize {
    const key = "\"compact_threshold\":";
    const at = std.mem.indexOf(u8, body, key) orelse return null;
    const rest = body[at + key.len ..];
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    return std.fmt.parseInt(usize, rest[0..end], 10) catch null;
}

pub fn bodyModel(body: []const u8) []const u8 {
    const key = "\"model\":\"";
    const at = std.mem.indexOf(u8, body, key) orelse return "";
    const rest = body[at + key.len ..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '"') orelse return ""];
}

/// True when the body replays a blob minted for a different model.
pub fn carriesForeignBlob(body: []const u8, model: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, body, pos, blob_prefix)) |at| {
        const rest = body[at + blob_prefix.len ..];
        const end = std.mem.indexOfAny(u8, rest, "#\"") orelse rest.len;
        if (!std.mem.eql(u8, rest[0..end], model)) return true;
        pos = at + blob_prefix.len;
    }
    return false;
}

fn serve(io: Io, server: *Io.net.Server, seen: *Seen) void {
    const gpa = std.heap.page_allocator;
    while (true) {
        const conn = server.accept(io) catch return;
        defer conn.close(io);
        var rbuf: [16 * 1024]u8 = undefined;
        var reader = Io.net.Stream.Reader.init(conn, io, &rbuf);
        const line = (reader.interface.takeDelimiter('\n') catch continue) orelse continue;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), stop_line)) return;
        if (!std.mem.startsWith(u8, line, "POST ")) continue;
        const compact_route = std.mem.indexOf(u8, line, "/responses/compact ") != null;
        var length: usize = 0;
        while (true) {
            const header = (reader.interface.takeDelimiter('\n') catch return) orelse return;
            if (std.mem.eql(u8, header, "\r") or header.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(header, "content-length:"))
                length = std.fmt.parseInt(usize, std.mem.trim(u8, header[15..], " \r"), 10) catch return;
        }
        const body = reader.interface.readAlloc(gpa, length) catch return;
        defer gpa.free(body);
        const model = bodyModel(body);
        if (carriesForeignBlob(body, model)) seen.foreign_blob = true;
        var reply_buf: [1024]u8 = undefined;
        const reply, const content_type = if (compact_route) blk: {
            seen.compact_posts += 1;
            seen.round_mints[seen.round] += 1;
            break :blk .{ std.fmt.bufPrint(&reply_buf, "{{\"output\":[{{\"type\":\"compaction\",\"encrypted_content\":\"" ++ blob_prefix ++ "{s}#{d}\"}}]}}", .{ model, seen.mints() }) catch return, "application/json" };
        } else blk: {
            seen.turn_posts += 1;
            if (seen.round_first_body[seen.round] == 0) seen.round_first_body[seen.round] = body.len;
            seen.max_turn_body = @max(seen.max_turn_body, body.len);
            // Like the provider: a request whose rendered window crosses the
            // directive's threshold is compacted in-stream into opaque state.
            // Bytes/3 stands in for its tokenizer, which counts this fixture's
            // filler denser than bytes/4 (the engine's own estimate agrees).
            const threshold = directiveThreshold(body);
            // Turn requests only: the pre-compaction note is a throwaway side
            // call whose reply never enters history.
            if (std.mem.indexOf(u8, body, "\"tool_choice\"") == null) seen.no_tools_posts += 1;
            if (threshold != null and std.mem.indexOf(u8, body, "\"tool_choice\"") != null) seen.directive_posts += 1;
            const in_stream = threshold != null and body.len / 3 >= threshold.?;
            if (in_stream) seen.round_mints[seen.round] += 1;
            var compaction_buf: [256]u8 = undefined;
            const compaction = if (in_stream)
                std.fmt.bufPrint(&compaction_buf, "data: {{\"type\":\"response.output_item.done\",\"item\":{{\"type\":\"compaction\",\"encrypted_content\":\"" ++ blob_prefix ++ "{s}#{d}\"}}}}\n\n", .{ model, seen.mints() }) catch return
            else
                "";
            const usage = seen.usage_exact orelse @max(body.len / 4, seen.usage_once);
            seen.usage_once = 0;
            break :blk .{
                std.fmt.bufPrint(&reply_buf,
                    \\{s}data: {{"type":"response.output_item.done","item":{{"type":"message","role":"assistant","content":[{{"type":"output_text","text":"Work summary: edits applied and verified."}}]}}}}
                    \\
                    \\data: {{"type":"response.completed","response":{{"id":"r1","status":"completed","usage":{{"input_tokens":{d},"output_tokens":8}}}}}}
                    \\
                    \\
                , .{ compaction, usage }) catch return,
                "text/event-stream",
            };
        };
        var wbuf: [1024]u8 = undefined;
        var writer = Io.net.Stream.Writer.init(conn, io, &wbuf);
        writer.interface.print("HTTP/1.1 200 OK\r\ncontent-type: {s}\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ content_type, reply.len, reply }) catch return;
        writer.interface.flush() catch {};
    }
}

pub fn releaseAccept(io: Io, server: *Io.net.Server) void {
    const address = server.socket.address;
    const stream = Io.net.IpAddress.connect(&address, io, .{ .mode = .stream }) catch return;
    defer stream.close(io);
    var buf: [64]u8 = undefined;
    var writer = Io.net.Stream.Writer.init(stream, io, &buf);
    writer.interface.writeAll(stop_line ++ "\n") catch {};
    writer.interface.flush() catch {};
}

pub fn filler(a: Allocator, len: usize, seed: u8) ![]u8 {
    const out = try a.alloc(u8, len);
    for (out, 0..) |*c, i| c.* = if (i % 61 == 60) ' ' else 'a' + @as(u8, @intCast((i + seed) % 26));
    return out;
}

fn assistantText(a: Allocator, text: []const u8) !Value {
    var part: std.json.ObjectMap = .empty;
    try part.put(a, "type", .{ .string = "output_text" });
    try part.put(a, "text", .{ .string = text });
    var content = std.json.Array.init(a);
    try content.append(.{ .object = part });
    var msg: std.json.ObjectMap = .empty;
    try msg.put(a, "type", .{ .string = "message" });
    try msg.put(a, "role", .{ .string = "assistant" });
    try msg.put(a, "content", .{ .array = content });
    return .{ .object = msg };
}

/// One completed tool step: the executor's work since its last request.
pub fn appendToolStep(root: *Agent, a: Allocator, id: []const u8, output_bytes: usize) !void {
    var call: std.json.ObjectMap = .empty;
    try call.put(a, "type", .{ .string = "function_call" });
    try call.put(a, "call_id", .{ .string = id });
    try call.put(a, "name", .{ .string = "read_file" });
    try call.put(a, "arguments", .{ .string = "{\"path\":\"src/foo.zig\"}" });
    try root.messages.append(.{ .object = call });
    var out: std.json.ObjectMap = .empty;
    try out.put(a, "type", .{ .string = "function_call_output" });
    try out.put(a, "call_id", .{ .string = id });
    try out.put(a, "output", .{ .string = try filler(a, output_bytes, @intCast(output_bytes % 7)) });
    try root.messages.append(.{ .object = out });
}

const Script = struct {
    var arena: Allocator = undefined;
    var url: []const u8 = "";
    /// The executor seat's own local URL: these seats do not share compaction
    /// state (orchestrator_mode.sharesCompactionState), #1996's path.
    var exec_url: []const u8 = "";
    var seen: *Seen = undefined;
    var calls: usize = 0;
    var models: [8][]const u8 = @splat("");
    /// Executor work per round, in bytes of tool output (0 = control size).
    var work_bytes: [2]usize = .{ 0, 0 };
    var round: usize = 0;
    var planner_estimate: [2]u64 = .{ 0, 0 };
    var planner_foreign: bool = false;
    var exec_rewrites: [2]u32 = .{ 0, 0 };

    fn reset(a: Allocator, u: []const u8, s: *Seen) void {
        arena = a;
        url = u;
        exec_url = std.fmt.allocPrint(a, "{s}?seat=executor", .{u}) catch u;
        seen = s;
        calls = 0;
        models = @splat("");
        work_bytes = .{ 0, 0 };
        round = 0;
        planner_estimate = .{ 0, 0 };
        planner_foreign = false;
        exec_rewrites = .{ 0, 0 };
    }

    fn runPhase(root: *Agent, _: *Keys, _: Allocator, _: ?*Io.Writer) anyerror![]const u8 {
        models[calls] = root.provider.model;
        calls += 1;
        // Every seat in this fixture is served locally, each at its own URL.
        root.provider.url = if (main_mod.plan_mode) url else exec_url;
        if (main_mod.plan_mode) {
            // Phase 1 on the planner: what its request would carry.
            try root.ensureRootTools(root.provider.kind);
            planner_estimate[round] = root.fullRequestEstimateTokens();
            const body = try root.buildBody(null, false, true, true);
            defer root.gpa.free(body);
            if (carriesForeignBlob(body, root.provider.model)) planner_foreign = true;
            orchestrator.g_handoff_plan = "edit src/foo.zig and src/bar.zig, then run zig build test";
            return "planned";
        }
        // Phase 2: the executor reads files, then the real loop sends.
        seen.round = round;
        const before = root.history_rewrites;
        try appendToolStep(root, arena, if (round == 0) "w0" else "w1", work_bytes[round]);
        const text = try root.runTurn();
        exec_rewrites[round] = root.history_rewrites -% before;
        return text;
    }
};

pub const SessionDir = struct {
    name: [40]u8,

    pub fn init() !SessionDir {
        var raw: [12]u8 = undefined;
        try std.testing.io.randomSecure(&raw);
        var d: SessionDir = .{ .name = undefined };
        @memcpy(d.name[0..16], "seat-roundtrip--");
        @memcpy(d.name[16..], &std.fmt.bytesToHex(raw, .lower));
        return d;
    }

    pub fn deinit(self: *const SessionDir) void {
        var buf: [96]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, ".graff/sessions/{s}", .{self.name}) catch return;
        Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
        // The pre-compaction note the real compaction wrote for this session.
        const note = std.fmt.bufPrint(&buf, ".graff/notes/{s}.notes.jsonl", .{self.name}) catch return;
        Io.Dir.cwd().deleteFile(std.testing.io, note) catch {};
    }
};

pub fn userTurn(root: *Agent, a: Allocator) !void {
    try root.messages.append(try named_work.responsesUserMessage(a, task));
}

/// Completed earlier conversation, no opaque state: `turns` exchanges of
/// `bytes` each.
fn seedHistory(root: *Agent, a: Allocator, turns: usize, bytes: usize) !void {
    root.messages.clearRetainingCapacity();
    for (0..turns) |i| {
        try root.messages.append(try named_work.responsesUserMessage(a, try std.fmt.allocPrint(a, "earlier question {d}: {s}", .{ i, try filler(a, bytes / 4, @intCast(i)) })));
        try root.messages.append(try assistantText(a, try filler(a, bytes, @intCast(i + 3))));
    }
}

pub fn setGlobals() void {
    orchestrator.g_mode = .auto;
    orchestrator.handoff_active = false;
    orchestrator.g_phase = .none;
    main_mod.plan_mode = false;
    main_mod.g_codex_ws = false;
    main_mod.json_mode = false;
    orch.g_arms = &.{};
    server_compact.g_server_compact_override = true; // the shipped default arm
    // 5% of the catalog windows: the executor compacts at 52,500 tokens and
    // this fixture's larger-window planner at 200,000.
    provider_mod.g_compact_pct_override = 5;
}

fn makeRoot(a: Allocator, client: *std.http.Client, url: []const u8, session: []const u8) !Agent {
    var root = try testAgentFor(a, "openai", .responses, "gpt-6-astra");
    root.provider.url = url;
    root.provider.context = 4_000_000;
    root.client = client;
    // The writer thread must not share std.testing.allocator.
    root.gpa = std.heap.smp_allocator;
    root.session_name = session;
    root.tracer = null;
    return root;
}

test "#1906: a seat round trip keeps the executor's compaction and the next hand-off does not recompact" {
    @import("session_writer.zig").resetForTest();
    const io = std.testing.io;
    const saved = Saved.save();
    defer saved.restore();
    setGlobals();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    defer @import("session_writer.zig").resetForTest();
    const a = arena_state.allocator();
    var sd = try SessionDir.init();
    defer sd.deinit();

    var addr = try Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try Io.net.IpAddress.listen(&addr, io, .{});
    defer server.deinit(io);
    var seen: Seen = .{};
    var peer = try io.concurrent(serve, .{ io, &server, &seen });
    defer peer.await(io);
    defer releaseAccept(io, &server);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/responses", .{server.socket.address.getPort()});
    var keys: Keys = .{ .values = @splat(null) };

    var root = try makeRoot(a, &client, url, &sd.name);
    const planner_model = root.provider.model;
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    const exec_at = exec.compactAt();
    try std.testing.expect(exec_at < root.provider.compactAt()); // larger-window planner

    // A long conversation with no opaque state, comfortably inside the
    // executor's window at the first hand-off.
    try seedHistory(&root, a, 6, 16 * 1024);
    try root.ensureRootTools(root.provider.kind);
    try userTurn(&root, a);
    const start_tokens = root.fullRequestEstimateTokens();
    try std.testing.expect(start_tokens + exec_at / 4 < exec_at);

    Script.reset(a, url, &seen);
    // Round 1: the executor's reads push the next request past its line, and
    // the provider then reports its window near the wall.
    Script.work_bytes = .{ (exec_at - start_tokens + 4_000) * 4, 2 * 1024 };
    seen.usage_once = exec.context - exec.context / 25;
    _ = try orchestrator_turn.run(&root, &keys, a, null, &Script.runPhase);
    try std.testing.expectEqualStrings(exec.model, Script.models[1]);
    try std.testing.expectEqualStrings(planner_model, root.provider.model);
    // The executor compacted, by whichever route its seat allows.
    try std.testing.expect(seen.round_mints[0] > 0 or Script.exec_rewrites[0] > 0);
    const after_round1 = root.fullRequestEstimateTokens();

    // Round 2: a short follow-up that hands off again.
    Script.round = 1;
    try userTurn(&root, a);
    _ = try orchestrator_turn.run(&root, &keys, a, null, &Script.runPhase);
    errdefer std.debug.print(
        "\n[#1906 seat round trip] exec compactAt={d} start={d} after_round1={d} round2_planner_request={d} round2_executor_first_body_tokens~{d} opaque_mints round1={d} round2={d} executor_rewrites round1={d} round2={d}\n",
        .{ exec_at, start_tokens, after_round1, Script.planner_estimate[1], seen.round_first_body[1] / 4, seen.round_mints[0], seen.round_mints[1], Script.exec_rewrites[0], Script.exec_rewrites[1] },
    );

    // Round 2 must not resend the expanded pre-compaction history: both seats'
    // next requests stay inside the hand-off headroom of the executor's line...
    try std.testing.expect(Script.planner_estimate[1] + exec_at / 4 < exec_at);
    try std.testing.expect(seen.round_first_body[1] / 4 + exec_at / 4 < exec_at);
    // ...nor compact again.
    try std.testing.expectEqual(@as(u32, 0), Script.exec_rewrites[1]);
    try std.testing.expectEqual(@as(usize, 0), seen.round_mints[1]);
    // No seat-bound opaque state was minted on the seat being left, so none
    // could ever reach another seat.
    try std.testing.expectEqual(@as(usize, 0), seen.mints());
    try std.testing.expectEqual(@as(usize, 0), seen.directive_posts);
    try std.testing.expect(!seen.foreign_blob and !Script.planner_foreign);
    try std.testing.expect(compaction_window.latestBlob(root.messages.items) == null);
    try std.testing.expectEqualStrings(planner_model, root.provider.model);
}

test "#1906 control: a low-context conversation switches seats with no compaction and no checkpoint restore" {
    @import("session_writer.zig").resetForTest();
    const io = std.testing.io;
    const saved = Saved.save();
    defer saved.restore();
    setGlobals();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    defer @import("session_writer.zig").resetForTest();
    const a = arena_state.allocator();
    var sd = try SessionDir.init();
    defer sd.deinit();

    var addr = try Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try Io.net.IpAddress.listen(&addr, io, .{});
    defer server.deinit(io);
    var seen: Seen = .{};
    var peer = try io.concurrent(serve, .{ io, &server, &seen });
    defer peer.await(io);
    defer releaseAccept(io, &server);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/responses", .{server.socket.address.getPort()});
    var keys: Keys = .{ .values = @splat(null) };

    var root = try makeRoot(a, &client, url, &sd.name);
    const planner_model = root.provider.model;
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    try seedHistory(&root, a, 2, 512);
    try userTurn(&root, a);

    Script.reset(a, url, &seen);
    Script.work_bytes = .{ 1024, 1024 };
    _ = try orchestrator_turn.run(&root, &keys, a, null, &Script.runPhase);
    try std.testing.expectEqual(@as(usize, 2), Script.calls);
    try std.testing.expectEqualStrings(planner_model, Script.models[0]);
    try std.testing.expectEqualStrings(exec.model, Script.models[1]);
    try std.testing.expectEqualStrings(planner_model, root.provider.model);
    try std.testing.expect(seen.turn_posts >= 1);
    try std.testing.expectEqual(@as(usize, 0), seen.mints());
    try std.testing.expectEqual(@as(u32, 0), root.history_rewrites); // no compaction, no restore
    try std.testing.expect(compaction_window.latestBlob(root.messages.items) == null);
}

test "#2035: orchestrator hand-off with heavy encrypted reasoning and low server usage does not compact" {
    const io = std.testing.io;
    const saved = Saved.save();
    defer saved.restore();
    setGlobals();
    provider_mod.g_compact_pct_override = null; // real 80% line: 270k executor compacts at 216k
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var sd = try SessionDir.init();
    defer sd.deinit();

    var addr = try Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try Io.net.IpAddress.listen(&addr, io, .{});
    defer server.deinit(io);
    var seen: Seen = .{};
    var peer = try io.concurrent(serve, .{ io, &server, &seen });
    defer peer.await(io);
    defer releaseAccept(io, &server);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/responses", .{server.socket.address.getPort()});
    var keys: Keys = .{ .values = @splat(null) };

    var root = try testAgentFor(a, "chatgpt-new", .responses, "gpt-6.2-sol");
    root.provider.url = url;
    root.provider.context = 500_000;
    root.client = &client;
    root.session_name = &sd.name;
    root.tracer = null;
    try root.ensureRootTools(.responses);
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    try std.testing.expectEqualStrings("gpt-6-luna", exec.model);
    try std.testing.expectEqual(@as(u64, 216_000), exec.compactAt());

    // ~920 KB of retained encrypted reasoning (bytes/4 > 216k), while the
    // server previously counted this exact history at 50k tokens.
    const ciphertext = try a.alloc(u8, 920_000);
    @memset(ciphertext, 'R');
    var reasoning: std.json.ObjectMap = .empty;
    try reasoning.put(a, "type", .{ .string = "reasoning" });
    try reasoning.put(a, "encrypted_content", .{ .string = ciphertext });
    try root.messages.append(try named_work.responsesUserMessage(a, "earlier turn"));
    try root.messages.append(.{ .object = reasoning });
    try userTurn(&root, a);
    @import("agent_context.zig").replaceContextTokens(&root, 50_000);
    try std.testing.expect(root.fullRequestEstimateTokens() > exec.compactAt());
    try std.testing.expectEqual(@as(u64, 50_000), root.effectiveContextTokens());

    Script.reset(a, url, &seen);
    seen.usage_exact = 51_000;
    Script.work_bytes = .{ 256, 0 };
    _ = try orchestrator_turn.run(&root, &keys, a, null, &Script.runPhase);

    try std.testing.expectEqual(@as(usize, 2), Script.calls);
    try std.testing.expectEqualStrings("gpt-6.2-sol", Script.models[0]);
    try std.testing.expectEqualStrings("gpt-6-luna", Script.models[1]);
    try std.testing.expectEqualStrings("gpt-6.2-sol", root.provider.model);
    // No client compaction on Phase 2 entry (no tools-off summary request),
    // and restoring the planner seat keeps the ~51k server count.
    try std.testing.expectEqual(@as(u32, 0), Script.exec_rewrites[0]);
    try std.testing.expectEqual(@as(u32, 0), root.history_rewrites);
    try std.testing.expect(seen.turn_posts >= 1);
    try std.testing.expectEqual(@as(usize, 0), seen.no_tools_posts);
    try std.testing.expectEqual(@as(usize, 0), seen.compact_posts);
    try std.testing.expectEqual(@as(usize, 0), seen.mints());
    try std.testing.expect(root.effectiveContextTokens() < 70_000);
}
