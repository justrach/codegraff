//! Opt-in local reader timings. No payload, header, tool argument or response ID is recorded.
const std = @import("std");
const Io = std.Io;

pub var enabled = false;
pub var private_ws = false;
var next_id: std.atomic.Value(u64) = .init(1);
pub const Route = enum { http1, http2, ws };
pub const Point = enum { ready, sent, headers, frame, item, arguments, text, reasoning, semantic };
const Fields = struct {
    ready: ?i64 = null,
    sent: ?i64 = null,
    headers: ?i64 = null,
    frame: ?i64 = null,
    item: ?i64 = null,
    arguments: ?i64 = null,
    text: ?i64 = null,
    reasoning: ?i64 = null,
    semantic: ?i64 = null,
};
pub const Timing = struct {
    io: Io,
    start: Io.Timestamp,
    route: ?Route = null,
    reused: ?bool = null,
    stages: Fields = .{},
    transitions: u32 = 0,
    body_bytes: usize = 0,
    delta: ?bool = null,

    pub fn select(t: *Timing, route: Route) void {
        // Do not combine milestones from a failed dial/redial with its successor.
        if (t.route != null) t.transitions += 1;
        t.route = route;
        t.stages = .{};
        t.reused = null;
        t.delta = null;
    }
    pub fn elapsed(t: *const Timing) i64 {
        return @intCast(@max(0, t.start.untilNow(t.io, .awake).toMilliseconds()));
    }
    pub fn mark(t: *Timing, comptime p: Point) void {
        const v = &@field(t.stages, @tagName(p));
        if (v.* == null) v.* = t.elapsed();
    }
    pub fn frame(t: *Timing, obj: std.json.ObjectMap) void {
        t.mark(.frame);
        const typ = obj.get("type") orelse return;
        if (typ != .string) return;
        if (std.mem.eql(u8, typ.string, "response.output_item.added")) t.mark(.item);
        const d = obj.get("delta") orelse return;
        if (d != .string or d.string.len == 0) return;
        if (std.mem.eql(u8, typ.string, "response.function_call_arguments.delta")) t.mark(.arguments) else if (std.mem.eql(u8, typ.string, "response.output_text.delta")) t.mark(.text) else if (std.mem.eql(u8, typ.string, "response.reasoning_summary_text.delta") or std.mem.eql(u8, typ.string, "response.reasoning_text.delta")) t.mark(.reasoning);
    }
};

pub fn wsEligible(owner: anytype, ws_enabled: bool) bool {
    return private_ws and ws_enabled and owner.sub and owner.worker_id != null and owner.call_kind == .child and
        !owner.ws_off and !owner.stream_quiet and !owner.compaction_request and !owner.server_compaction_request and
        owner.provider.kind == .responses and std.mem.eql(u8, owner.provider.id, "codex");
}

/// The checkpoint has no connection or response ID. Retire both on seat or
/// policy transitions, including transitions into a maintenance request.
pub fn retire(owner: anytype) void {
    if (owner.codex_ws) |socket| socket.dead = true;
    owner.closeCodexWs();
}
pub fn beforeBuild(owner: anytype, ws_enabled: bool) void {
    if (private_ws and owner.sub and owner.codex_ws != null and !wsEligible(owner, ws_enabled)) retire(owner);
}

pub fn wsReady(t: *Timing, reused: bool) void {
    t.reused = reused;
    t.mark(.ready);
}
pub fn wsSent(t: *Timing, body: []const u8) void {
    t.body_bytes = body.len;
    t.delta = std.mem.indexOf(u8, body, "\"previous_response_id\":") != null;
    t.mark(.sent);
}

pub fn measure(owner: anytype, body: []const u8, comptime send: anytype) ![]u8 {
    if (!enabled or !owner.sub or owner.tracer == null or owner.provider.kind != .responses) return send(owner, body);
    const tr = owner.tracer.?;
    var t: Timing = .{ .io = owner.io, .start = .now(owner.io, .awake), .body_bytes = body.len };
    const id = next_id.fetchAdd(1, .monotonic);
    owner.worker_timing = &t;
    defer owner.worker_timing = null;
    var ok = false;
    defer tr.write(.{ .t = tr.elapsedMs(), .ev = "worker_transport", .attempt = id, .worker_id = owner.worker_id, .route = t.route, .reused = t.reused, .delta = t.delta, .body_bytes = t.body_bytes, .transitions = t.transitions, .stages_ms = t.stages, .total_ms = t.elapsed(), .ok = ok });
    const result = try send(owner, body);
    ok = true;
    return result;
}

test "worker websocket experiment is limited to owned retained child turns" {
    const Agent = @import("agent.zig").Agent;
    var worker: Agent = undefined;
    worker.sub = true;
    worker.worker_id = "owned";
    worker.call_kind = .child;
    worker.ws_off = false;
    worker.stream_quiet = false;
    worker.compaction_request = false;
    worker.server_compaction_request = false;
    worker.provider.kind = .responses;
    worker.provider.id = "codex";
    const prior = private_ws;
    defer private_ws = prior;
    private_ws = false;
    try std.testing.expect(!wsEligible(&worker, true));
    private_ws = true;
    try std.testing.expect(wsEligible(&worker, true));
    try std.testing.expect(!wsEligible(&worker, false));
    worker.compaction_request = true;
    try std.testing.expect(!wsEligible(&worker, true));
    worker.compaction_request = false;
    worker.worker_id = null;
    try std.testing.expect(!wsEligible(&worker, true));
    worker.worker_id = "owned";
    worker.provider.id = "other";
    try std.testing.expect(!wsEligible(&worker, true));
}

test "reader timing separates lifecycle frames and actual nonempty argument bytes" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var t: Timing = .{ .io = std.testing.io, .start = .now(std.testing.io, .awake) };
    t.select(.ws);
    for ([_][]const u8{ "{\"type\":\"response.created\"}", "{\"type\":\"response.output_item.added\"}", "{\"type\":\"response.function_call_arguments.delta\",\"delta\":\"\"}" }) |s|
        t.frame((try std.json.parseFromSliceLeaky(std.json.Value, a.allocator(), s, .{})).object);
    try std.testing.expect(t.stages.frame != null and t.stages.item != null and t.stages.arguments == null);
    t.frame((try std.json.parseFromSliceLeaky(std.json.Value, a.allocator(), "{\"type\":\"response.function_call_arguments.delta\",\"delta\":\"private\"}", .{})).object);
    try std.testing.expect(t.stages.arguments != null and t.stages.text == null);
    t.select(.http1);
    try std.testing.expect(t.stages.arguments == null and t.transitions == 1);
}
