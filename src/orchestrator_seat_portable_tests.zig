//! Two models of one provider on one wire share its server compaction state.
//! An Auto hand-off between them compacts during the executor's pass and the
//! planner continues from that state: no expansion on the way back, no second
//! compaction. #1906's scripted local Responses backend, except that the
//! window it compacts and bills starts at the newest compaction item, as the
//! provider's does, and the executor's pass stays open on a tool call.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const main_mod = @import("main.zig");
const Agent = @import("agent.zig").Agent;
const Keys = @import("provider.zig").Keys;
const provider_mod = @import("provider.zig");
const orchestrator = @import("orchestrator_mode.zig");
const orchestrator_turn = @import("orchestrator_turn.zig");
const compaction_window = @import("compaction_window.zig");
const fx = @import("orchestrator_seat_compaction_tests.zig");
const testAgentFor = @import("agent_request_body_responses.zig").testAgentFor;

const Req = struct {
    on_planner: bool,
    /// Tokens (bytes/3, as #1906's fixture counts them) of the request from
    /// its newest compaction item on: what the provider actually reads.
    window: usize,
    carries_blob: bool,
    foreign: bool,
};

const Seen = struct {
    planner: []const u8 = "",
    reject_foreign: bool = false,
    round: usize = 0,
    mints: [2]usize = .{ 0, 0 },
    rejected: usize = 0,
    usage_once: usize = 0,
    /// The next turn reply asks for one more read instead of answering: the
    /// executor is mid-pass.
    call_once: bool = false,
    reqs: [16]Req = undefined,
    n: usize = 0,

    fn turnRequests(self: *const Seen) []const Req {
        return self.reqs[0..self.n];
    }
};

fn rendered(body: []const u8) usize {
    return (body.len - (std.mem.lastIndexOf(u8, body, fx.blob_prefix) orelse 0)) / 3;
}

fn serve(io: Io, server: *Io.net.Server, seen: *Seen) void {
    const gpa = std.heap.page_allocator;
    while (true) {
        const conn = server.accept(io) catch return;
        defer conn.close(io);
        var rbuf: [16 * 1024]u8 = undefined;
        var reader = Io.net.Stream.Reader.init(conn, io, &rbuf);
        const line = (reader.interface.takeDelimiter('\n') catch continue) orelse continue;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), fx.stop_line)) return;
        if (!std.mem.startsWith(u8, line, "POST ")) continue;
        var length: usize = 0;
        while (true) {
            const header = (reader.interface.takeDelimiter('\n') catch return) orelse return;
            if (std.mem.eql(u8, header, "\r") or header.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(header, "content-length:"))
                length = std.fmt.parseInt(usize, std.mem.trim(u8, header[15..], " \r"), 10) catch return;
        }
        const body = reader.interface.readAlloc(gpa, length) catch return;
        defer gpa.free(body);
        const model = fx.bodyModel(body);
        const window = rendered(body);
        const foreign = fx.carriesForeignBlob(body, model);
        // Turn requests only: a pre-compaction note is a throwaway side call.
        const turn = std.mem.indexOf(u8, body, "\"tool_choice\"") != null;
        if (turn and seen.n < seen.reqs.len) {
            seen.reqs[seen.n] = .{
                .on_planner = std.mem.eql(u8, model, seen.planner),
                .window = window,
                .carries_blob = std.mem.indexOf(u8, body, fx.blob_prefix) != null,
                .foreign = foreign,
            };
            seen.n += 1;
        }
        var reply_buf: [1024]u8 = undefined;
        var compaction_buf: [256]u8 = undefined;
        const status, const content_type, const reply = if (foreign and seen.reject_foreign) blk: {
            seen.rejected += 1;
            break :blk .{ "400 Bad Request", "application/json", "{\"error\":{\"message\":\"The encrypted content could not be verified.\",\"type\":\"invalid_request_error\",\"code\":\"invalid_encrypted_content\"}}" };
        } else blk: {
            const threshold = fx.directiveThreshold(body);
            const in_stream = turn and threshold != null and window >= threshold.?;
            if (in_stream) seen.mints[seen.round] += 1;
            const compaction = if (in_stream)
                std.fmt.bufPrint(&compaction_buf, "data: {{\"type\":\"response.output_item.done\",\"item\":{{\"type\":\"compaction\",\"encrypted_content\":\"" ++ fx.blob_prefix ++ "{s}#{d}\"}}}}\n\n", .{ model, seen.mints[0] + seen.mints[1] }) catch return
            else
                "";
            const usage = @max(window, seen.usage_once);
            seen.usage_once = 0;
            const item = if (turn and seen.call_once)
                \\{"type":"function_call","call_id":"next","name":"read_file","arguments":"{\"path\":\"src/orchestrator_seat_portable_missing.zig\"}"}
            else
                \\{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Work summary: edits applied and verified."}]}
            ;
            if (turn) seen.call_once = false;
            break :blk .{
                "200 OK", "text/event-stream",
                std.fmt.bufPrint(&reply_buf,
                    \\{s}data: {{"type":"response.output_item.done","item":{s}}}
                    \\
                    \\data: {{"type":"response.completed","response":{{"id":"r1","status":"completed","usage":{{"input_tokens":{d},"output_tokens":8}}}}}}
                    \\
                    \\
                , .{ compaction, item, usage }) catch return,
            };
        };
        var wbuf: [1024]u8 = undefined;
        var writer = Io.net.Stream.Writer.init(conn, io, &wbuf);
        writer.interface.print("HTTP/1.1 {s}\r\ncontent-type: {s}\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ status, content_type, reply.len, reply }) catch return;
        writer.interface.flush() catch {};
    }
}

/// One tool batch of reads: every call, then every result, each result small
/// enough to reach the wire whole.
fn appendReadBatch(root: *Agent, a: Allocator, total_bytes: usize) !void {
    const chunk = 12 * 1024;
    const n = (total_bytes + chunk - 1) / chunk;
    for (0..n) |i| {
        var call: std.json.ObjectMap = .empty;
        try call.put(a, "type", .{ .string = "function_call" });
        try call.put(a, "call_id", .{ .string = try std.fmt.allocPrint(a, "read{d}", .{i}) });
        try call.put(a, "name", .{ .string = "read_file" });
        try call.put(a, "arguments", .{ .string = try std.fmt.allocPrint(a, "{{\"path\":\"src/part{d}.zig\"}}", .{i}) });
        try root.messages.append(.{ .object = call });
    }
    for (0..n) |i| {
        var out: std.json.ObjectMap = .empty;
        try out.put(a, "type", .{ .string = "function_call_output" });
        try out.put(a, "call_id", .{ .string = try std.fmt.allocPrint(a, "read{d}", .{i}) });
        try out.put(a, "output", .{ .string = try fx.filler(a, chunk, @intCast(i)) });
        try root.messages.append(.{ .object = out });
    }
}

const Script = struct {
    var arena: Allocator = undefined;
    var seen: *Seen = undefined;
    var round: usize = 0;
    /// The executor's one large tool batch in round 0, in bytes of output.
    var read_bytes: usize = 0;
    /// Usage the reply to the executor's large batch reports: its window near the wall.
    var wall_usage: usize = 0;
    /// The provider the executor's pass falls back to before its first
    /// request, as providers.runSinglePhaseWithFallback moves it.
    var fallback: ?provider_mod.Provider = null;

    fn runPhase(root: *Agent, _: *Keys, _: Allocator, _: ?*Io.Writer) anyerror![]const u8 {
        if (main_mod.plan_mode) {
            orchestrator.g_handoff_plan = "edit src/foo.zig and src/bar.zig, then run zig build test";
            return "planned";
        }
        seen.round = round;
        if (fallback) |p| {
            _ = try @import("providers.zig").applyFallbackProvider(root, arena, p);
            fallback = null;
        }
        if (round == 0) {
            // The large batch is read; the model asks for one more file.
            try appendReadBatch(root, arena, read_bytes);
            seen.usage_once = wall_usage;
            seen.call_once = true;
        }
        return root.runTurn();
    }
};

const Fixture = struct {
    saved: fx.Saved,
    codex_url: ?[]const u8,
    executor_seat: bool,
    arena_state: std.heap.ArenaAllocator,
    sd: fx.SessionDir,
    server: Io.net.Server,
    seen: Seen,
    client: std.http.Client,
    url: []const u8,

    fn init(self: *Fixture) !void {
        // A previous case may still have the session writer on the testing
        // allocator. Join it before this case allocates.
        @import("session_writer.zig").resetForTest();
        self.saved = fx.Saved.save();
        self.codex_url = provider_mod.g_codex_url_override;
        self.executor_seat = orchestrator.g_executor_seat;
        fx.setGlobals();
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.sd = try fx.SessionDir.init();
        var addr = try Io.net.IpAddress.parseLiteral("127.0.0.1:0");
        self.server = try Io.net.IpAddress.listen(&addr, std.testing.io, .{});
        self.seen = .{};
        self.client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
        self.url = try std.fmt.allocPrint(self.arena_state.allocator(), "http://127.0.0.1:{d}/v1/responses", .{self.server.socket.address.getPort()});
        // Both seats resolve to this endpoint: one provider, one wire.
        provider_mod.g_codex_url_override = self.url;
    }

    fn deinit(self: *Fixture) void {
        // Autosave is still on the writer thread when the turn returns. Join
        // it before the testing allocator looks for leaks.
        @import("session_writer.zig").resetForTest();
        self.client.deinit();
        self.server.deinit(std.testing.io);
        self.sd.deinit();
        self.arena_state.deinit();
        provider_mod.g_codex_url_override = self.codex_url;
        orchestrator.g_executor_seat = self.executor_seat;
        self.saved.restore();
    }

    fn root(self: *Fixture) !Agent {
        const a = self.arena_state.allocator();
        var r = try testAgentFor(a, "codex", .responses, "gpt-6-astra");
        // The writer thread must not share std.testing.allocator.
        r.gpa = std.heap.smp_allocator;
        r.provider = r.provider.withModel("gpt-6-astra");
        r.client = &self.client;
        r.session_name = &self.sd.name;
        r.tracer = null;
        r.messages.clearRetainingCapacity();
        try r.ensureRootTools(r.provider.kind);
        try fx.userTurn(&r, a);
        self.seen.planner = r.provider.model;
        Script.arena = a;
        Script.seen = &self.seen;
        Script.round = 0;
        Script.wall_usage = 0;
        Script.fallback = null;
        return r;
    }
};

test "an Auto hand-off between same-provider seats compacts during the executor's pass and the planner continues from it" {
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var peer = try io.concurrent(serve, .{ io, &f.server, &f.seen });
    defer peer.await(io);
    defer fx.releaseAccept(io, &f.server);
    var keys: Keys = .{ .values = @splat(null) };

    var root = try f.root();
    defer root.tools_used.deinit(root.gpa);
    const planner = root.provider.model;
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    try std.testing.expectEqualStrings(root.provider.url, exec.url);
    const exec_at = exec.compactAt();
    // Nothing precedes the turn; one tool batch carries the executor past its line.
    Script.read_bytes = exec_at * 4;
    _ = try orchestrator_turn.run(&root, &keys, f.arena_state.allocator(), null, &Script.runPhase);
    const reqs = f.seen.turnRequests();
    errdefer for (f.seen.turnRequests(), 0..) |r, i| std.debug.print("\nreq {d}: planner={} window={d} blob={} foreign={}", .{ i, r.on_planner, r.window, r.carries_blob, r.foreign });

    // The executor's crossing request is compacted on its own seat...
    try std.testing.expectEqual(@as(usize, 1), f.seen.mints[0]);
    try std.testing.expect(reqs.len >= 2 and !reqs[0].on_planner and reqs[0].window >= exec_at);
    // ...and every request it sends after that is sent from the compacted state.
    for (reqs[1..]) |r| try std.testing.expect(!r.on_planner and r.carries_blob and r.window + exec_at / 4 < exec_at);
    const round1 = reqs.len;
    // The planner has the turn back with the item in history: nothing expanded.
    try std.testing.expectEqualStrings(planner, root.provider.model);
    try std.testing.expect(compaction_window.latestBlob(root.messages.items) != null);

    // The next turn starts on the planner from the compacted history and
    // compacts nothing again.
    Script.round = 1;
    try fx.userTurn(&root, f.arena_state.allocator());
    _ = try orchestrator_turn.run(&root, &keys, f.arena_state.allocator(), null, &Script.runPhase);
    const next = f.seen.turnRequests()[round1];
    try std.testing.expect(next.on_planner and next.carries_blob);
    try std.testing.expect(next.window + exec_at / 4 < exec_at);
    try std.testing.expectEqual(@as(usize, 0), f.seen.mints[1]);
}

test "#1906 on same-provider seats: a compaction the executor's pass cut history to survives the return to the planner" {
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var peer = try io.concurrent(serve, .{ io, &f.server, &f.seen });
    defer peer.await(io);
    defer fx.releaseAccept(io, &f.server);
    var keys: Keys = .{ .values = @splat(null) };

    var root = try f.root();
    defer root.tools_used.deinit(root.gpa);
    const planner = root.provider.model;
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    const exec_at = exec.compactAt();
    Script.read_bytes = exec_at * 4;
    // The provider then reports the window near the wall, so the executor's
    // next request forces a compaction that cuts history to its item and
    // retains the checkpoint a seat change would expand.
    Script.wall_usage = exec.context - exec.context / 25;
    _ = try orchestrator_turn.run(&root, &keys, f.arena_state.allocator(), null, &Script.runPhase);
    try std.testing.expect(f.seen.mints[0] >= 1);
    try std.testing.expectEqualStrings(planner, root.provider.model);
    try std.testing.expectEqual(@as(?usize, 0), compaction_window.latestBlob(root.messages.items));
    const after_round1 = root.messages.items.len;
    errdefer std.debug.print("\n[#1906 same-provider] items after round 1={d} now={d} mints={d}/{d}\n", .{ after_round1, root.messages.items.len, f.seen.mints[0], f.seen.mints[1] });

    Script.round = 1;
    try fx.userTurn(&root, f.arena_state.allocator());
    const first_next = f.seen.n;
    _ = try orchestrator_turn.run(&root, &keys, f.arena_state.allocator(), null, &Script.runPhase);
    const next = f.seen.turnRequests()[first_next];
    try std.testing.expect(next.on_planner and next.carries_blob);
    try std.testing.expect(next.window + exec_at / 4 < exec_at);
    try std.testing.expectEqual(@as(usize, 0), f.seen.mints[1]);
    try std.testing.expectEqual(@as(?usize, 0), compaction_window.latestBlob(root.messages.items));
}

test "a planner that rejects the executor's compaction item on its first request continues from the retained input" {
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var peer = try io.concurrent(serve, .{ io, &f.server, &f.seen });
    defer peer.await(io);
    defer fx.releaseAccept(io, &f.server);
    var keys: Keys = .{ .values = @splat(null) };

    var root = try f.root();
    defer root.tools_used.deinit(root.gpa);
    const planner = root.provider.model;
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    // A planner whose line is far away keeps the executor's item where it
    // was minted, after its own input: nothing cuts history to it.
    root.provider.context = 4_000_000;
    Script.read_bytes = exec.compactAt() * 4;
    _ = try orchestrator_turn.run(&root, &keys, f.arena_state.allocator(), null, &Script.runPhase);
    try std.testing.expectEqual(@as(usize, 1), f.seen.mints[0]);
    try std.testing.expect(compaction_window.latestBlob(root.messages.items).? > 0);

    // This provider binds compaction state to the model that minted it.
    f.seen.reject_foreign = true;
    Script.round = 1;
    try fx.userTurn(&root, f.arena_state.allocator());
    const first_next = f.seen.n;
    _ = try orchestrator_turn.run(&root, &keys, f.arena_state.allocator(), null, &Script.runPhase);
    const sent = f.seen.turnRequests()[first_next..];
    try std.testing.expectEqual(@as(usize, 1), f.seen.rejected);
    try std.testing.expect(sent.len >= 2 and sent[0].foreign and sent[1].on_planner and !sent[1].carries_blob);
    try std.testing.expect(sent[1].window >= exec.compactAt()); // the input the item summarized, resent
    try std.testing.expectEqualStrings(planner, root.provider.model);
    try std.testing.expect(compaction_window.latestBlob(root.messages.items) == null);
}

test "an executor pass that falls back to another provider compacts in plain text, as #1996's seats do" {
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var peer = try io.concurrent(serve, .{ io, &f.server, &f.seen });
    defer peer.await(io);
    defer fx.releaseAccept(io, &f.server);
    var keys: Keys = .{ .values = @splat(null) };

    var root = try f.root();
    defer root.tools_used.deinit(root.gpa);
    const planner = root.provider.model;
    const exec = orchestrator.resolveExecutor(root.provider, root.reasoning).?;
    // The hand-off is decided on one provider; the pass then runs on another,
    // which has a server compaction arm of its own.
    var other = exec;
    other.id = "chatgpt-new";
    try std.testing.expect(!orchestrator.sharesCompactionState(other, root.provider));
    Script.fallback = other;
    Script.read_bytes = exec.compactAt() * 4;
    _ = try orchestrator_turn.run(&root, &keys, f.arena_state.allocator(), null, &Script.runPhase);
    errdefer for (f.seen.turnRequests(), 0..) |r, i| std.debug.print("\nreq {d}: planner={} window={d} blob={} foreign={}", .{ i, r.on_planner, r.window, r.carries_blob, r.foreign });

    // Nothing opaque was minted on a seat the planner cannot read it from...
    try std.testing.expect(f.seen.n >= 1);
    try std.testing.expectEqual(@as(usize, 0), f.seen.mints[0]);
    for (f.seen.turnRequests()) |r| try std.testing.expect(!r.carries_blob);
    // ...so the planner has the turn back with nothing to expand.
    try std.testing.expectEqualStrings(planner, root.provider.model);
    try std.testing.expect(compaction_window.latestBlob(root.messages.items) == null);
}
