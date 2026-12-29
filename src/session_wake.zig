//! One-line user-role inject used by job_notify, schedule, and channel
//! workers. Same shape as a finished-job wake: history + session_notice.

const std = @import("std");

const agent_mod = @import("agent.zig");
const engine_sink = @import("engine_sink.zig");
const Agent = agent_mod.Agent;

pub fn inject(root: *Agent, text: []const u8) void {
    if (root.sub or text.len == 0) return;
    const owned = root.arena.dupe(u8, text) catch return;
    root.messages.append(message(root.arena, owned) catch return) catch return;
    engine_sink.forAgent(root).emit(root.io, .{ .session_notice = .{ .text = owned, .tone = .dim } });
}

pub fn injectSteer(root: *Agent, text: []const u8) void {
    if (root.sub or text.len == 0) return;
    const owned = root.arena.dupe(u8, text) catch return;
    root.messages.append(steerMessage(root.arena, owned) catch return) catch return;
    engine_sink.forAgent(root).emit(root.io, .{ .session_notice = .{ .text = owned, .tone = .dim } });
}

/// Persisted provenance, never a provider API field. Text is not an identity.
pub const origin_key = "_graff_origin";
pub const steer_origin = "steer";
const handoff_origin = "compaction";

/// A handoff is not a human prompt, but it can replace the last one on disk.
pub fn isHandoff(m: std.json.Value) bool {
    if (m != .object) return false;
    const v = m.object.get(origin_key) orelse return false;
    return v == .string and std.mem.eql(u8, v.string, handoff_origin);
}
pub fn handoffMessage(a: std.mem.Allocator, kind: @import("provider.zig").Provider.Kind, text: []const u8) !std.json.Value {
    var m = try typedMessage(a, kind, text);
    try m.object.put(a, origin_key, .{ .string = handoff_origin });
    return m;
}
pub fn isSteer(m: std.json.Value) bool {
    if (m != .object) return false;
    const v = m.object.get(origin_key) orelse return false;
    return v == .string and std.mem.eql(u8, v.string, steer_origin);
}
pub fn isNotice(m: std.json.Value) bool {
    if (m != .object) return false;
    const v = m.object.get(origin_key) orelse return false;
    // #1333: hot-context updates are notices too, with their own origin. So are
    // loaded-tool announcements, which DeepSeek gets user-role (ADR 0221).
    return v == .string and (std.mem.eql(u8, v.string, "notification") or std.mem.eql(u8, v.string, steer_origin) or
        std.mem.eql(u8, v.string, handoff_origin) or
        std.mem.eql(u8, v.string, "hot_context") or std.mem.eql(u8, v.string, @import("additional_tools.zig").item_type));
}
pub fn message(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return mark(a, try @import("messages.zig").textMessage(a, "user", text));
}
pub fn steerMessage(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    var m = try @import("messages.zig").textMessage(a, "user", text);
    try m.object.put(a, origin_key, .{ .string = steer_origin });
    return m;
}
pub fn typedMessage(a: std.mem.Allocator, kind: @import("provider.zig").Provider.Kind, text: []const u8) !std.json.Value {
    return mark(a, if (kind == .interactions)
        try @import("interactions_steps.zig").userInput(a, text)
    else
        try @import("messages.zig").textMessage(a, "user", text));
}
pub fn mark(a: std.mem.Allocator, source: std.json.Value) !std.json.Value {
    var m = source;
    try m.object.put(a, origin_key, .{ .string = "notification" });
    return m;
}
pub fn copyOrigin(a: std.mem.Allocator, source: std.json.Value, dest: std.json.Value) !std.json.Value {
    var m = dest;
    if (isHandoff(source) and m == .object)
        try m.object.put(a, origin_key, .{ .string = handoff_origin })
    else if (isSteer(source) and m == .object)
        try m.object.put(a, origin_key, .{ .string = steer_origin })
    else if (isNotice(source) and m == .object)
        try m.object.put(a, origin_key, .{ .string = "notification" });
    return m;
}
/// Preserve provider-native fields and ordering, excluding only our provenance.
pub fn writeWire(s: *std.json.Stringify, m: std.json.Value) !void {
    if (m != .object) return s.write(m);
    try s.beginObject();
    var it = m.object.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, origin_key)) continue;
        try s.objectField(kv.key_ptr.*);
        try s.write(kv.value_ptr.*);
    }
    try s.endObject();
}
/// writeWire for a Responses request `input`. grok (xAI family) drops reasoning
/// items: their `encrypted_content` blobs only decrypt inside a live chain (ADR
/// 0002), and grok rides full-resend over the held socket, so replaying a blob
/// fails with xAI's "Could not decrypt the provided encrypted_content". Writing
/// nothing omits the item from the enclosing array. grok reasoning is blob-only
/// (no summary), so dropping it costs no readable context — the blob was never
/// decryptable cross-request anyway.
pub fn writeWireInput(s: *std.json.Stringify, m: std.json.Value, model: []const u8) !void {
    if (dropReasoningFor(model, m)) return;
    try writeWire(s, m);
}

/// Filters hosted-only search items (Codex `tool_search_*`, xAI `x_search_*`)
/// when serializing onto any other Responses provider route (#1907).
pub fn writeResponsesInput(s: *std.json.Stringify, m: std.json.Value, provider_id: []const u8, model: []const u8) !void {
    if (dropReasoningFor(model, m)) return;
    if (!std.mem.eql(u8, provider_id, "codex") and @import("codex_tool_search.zig").isHostedSearchItem(m)) return;
    if (!std.mem.eql(u8, provider_id, "xai") and isXaiSearchItem(m)) return;
    try writeWire(s, m);
}

fn isXaiSearchItem(m: std.json.Value) bool {
    if (m != .object) return false;
    const t = m.object.get("type") orelse return false;
    return t == .string and (std.mem.eql(u8, t.string, "x_search_call") or std.mem.eql(u8, t.string, "x_search_output"));
}

fn dropReasoningFor(model: []const u8, m: std.json.Value) bool {
    if (!@import("effort_route.zig").grokFamily(model)) return false;
    if (m != .object) return false;
    const t = m.object.get("type") orelse return false;
    return t == .string and std.mem.eql(u8, t.string, "reasoning");
}

pub fn writeWireArray(s: *std.json.Stringify, items: []const std.json.Value) !void {
    try s.beginArray();
    for (items) |m| try writeWire(s, m);
    try s.endArray();
}

/// Legacy prefixes from the retired `peer_message` stack, recognized so old
/// saved `.session.json` files stay clean across resume, compaction, and titles.
pub fn isLegacyPeerInjectContent(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "[peer] ") or
        std.mem.startsWith(u8, text, "[peer message ") or
        std.mem.startsWith(u8, text, "[presence] ") or
        std.mem.startsWith(u8, text, "[daddy] ");
}

pub fn isLegacyPeerInject(m: std.json.Value) bool {
    if (m != .object) return false;
    const content = m.object.get("content") orelse return false;
    return switch (content) {
        .string => |s| isLegacyPeerInjectContent(s),
        .array => |arr| blk: {
            for (arr.items) |block| {
                if (block != .object) continue;
                const typ = block.object.get("type") orelse continue;
                if (typ != .string) continue;
                if (!std.mem.eql(u8, typ.string, "text") and !std.mem.eql(u8, typ.string, "input_text")) continue;
                const tx = block.object.get("text") orelse continue;
                if (tx == .string and tx.string.len > 0) break :blk isLegacyPeerInjectContent(tx.string);
            }
            break :blk false;
        },
        else => false,
    };
}

pub fn isHumanUserTurn(m: std.json.Value) bool {
    if (m != .object) return false;
    if (m.object.get("type")) |kind| {
        if (kind == .string and std.mem.eql(u8, kind.string, "user_input"))
            return !isLegacyPeerInjectContent(@import("messages.zig").userPromptText(m) orelse return false);
    }
    const role = m.object.get("role") orelse return false;
    if (role != .string or !std.mem.eql(u8, role.string, "user")) return false;
    return !isNotice(m) and !isLegacyPeerInject(m);
}

pub fn messagesForSave(arena: std.mem.Allocator, items: []const std.json.Value) !std.json.Array {
    var out = std.json.Array.init(arena);
    for (items) |m| {
        if (isLegacyPeerInject(m)) continue;
        try out.append(m);
    }
    return out;
}

pub fn dropUnsentInjects(msgs: *std.json.Array) void {
    var start = msgs.items.len;
    while (start > 0) : (start -= 1) {
        const m = msgs.items[start - 1];
        if (m != .object) break;
        const role = m.object.get("role") orelse break;
        if (role != .string or !std.mem.eql(u8, role.string, "user")) break;
    }
    var i = start;
    while (i < msgs.items.len) {
        if (isLegacyPeerInject(msgs.items[i])) {
            _ = msgs.orderedRemove(i);
            continue;
        }
        i += 1;
    }
}

pub fn dropAllInjects(msgs: *std.json.Array) void {
    var i: usize = 0;
    while (i < msgs.items.len) {
        if (isLegacyPeerInject(msgs.items[i])) {
            _ = msgs.orderedRemove(i);
            continue;
        }
        i += 1;
    }
}

test "inject is a no-op on subagents" {
    var root: Agent = undefined;
    root.sub = true;
    root.messages = std.json.Array.init(std.testing.allocator);
    inject(&root, "hi");
    try std.testing.expectEqual(@as(usize, 0), root.messages.items.len);
}

test "inject appends a user-role line on the root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const drop = struct {
        fn emit(_: *anyopaque, _: engine_sink.Stamped) void {}
    };
    const vt = engine_sink.VTable{ .emit = drop.emit, .durable = false };
    var root: Agent = undefined;
    root.sub = false;
    root.arena = arena_state.allocator();
    root.messages = std.json.Array.init(arena_state.allocator());
    root.sink = .{ .ctx = undefined, .vt = &vt };
    inject(&root, "wake up");
    try std.testing.expectEqual(@as(usize, 1), root.messages.items.len);
    try std.testing.expect(isNotice(root.messages.items[0]));
    try std.testing.expectEqualStrings("user", root.messages.items[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("wake up", root.messages.items[0].object.get("content").?.string);
}

test "notification provenance survives saved JSON and conversation adoption without claiming identical user text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var cv = @import("repl_convo.zig").Conversation.init(std.testing.allocator);
    defer cv.deinit();
    try cv.adopt(&.{.{ .role = .user, .text = "wake up", .notification = true }});
    try cv.adopt(&.{.{ .role = .user, .text = "wake up" }});
    try std.testing.expectEqual(@as(usize, 2), cv.len());
    const saved = try messagesForSave(a, cv.list().items);
    var aw: std.Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    try s.write(std.json.Value{ .array = saved });
    const restored = try std.json.parseFromSliceLeaky(std.json.Value, a, aw.written(), .{});
    try std.testing.expect(isNotice(restored.array.items[0]));
    try std.testing.expect(!isHumanUserTurn(restored.array.items[0]));
    try std.testing.expect(!isNotice(restored.array.items[1]));
    try std.testing.expect(isHumanUserTurn(restored.array.items[1]));
    try std.testing.expectEqualStrings("wake up", @import("messages.zig").latestUserText(restored.array.items));
}

test "notification metadata stays off chat, responses and anthropic wires including cache branches" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = try message(a, "wake up");
    var msgs = std.json.Array.init(a);
    try msgs.append(m);
    try msgs.append(m); // exercise both the prefix and final cache breakpoint
    const serde = @import("serde.zig");
    for (0..6) |mode| {
        var aw: std.Io.Writer.Allocating = .init(a);
        var s: std.json.Stringify = .{ .writer = &aw.writer };
        if (mode == 0) try writeWireArray(&s, msgs.items) else if (mode == 1)
            try serde.writeOpenAIMessageNormalized(&s, m)
        else
            try serde.writeAnthropicMessages(&s, msgs, if (mode & 1 == 1) @import("cache_ttl.zig").ephemeral else null, mode & 2 == 2);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), origin_key) == null);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "wake up") != null);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\"role\":\"user\"") != null);
    }
    try std.testing.expect(isNotice(m)); // serialization must not mutate the saved object
}

test "internal notes retain provenance and do not replace the human request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const messages = @import("messages.zig");
    for ([_]@import("provider.zig").Provider.Kind{ .openai, .responses, .anthropic, .interactions }) |kind| {
        const human = try @import("named_work.zig").userNudge(a, kind, "Explain parser.zig");
        const note = try messages.userNote(a, kind, "Internal completion reminder");
        try std.testing.expect(!isNotice(human));
        try std.testing.expect(isNotice(note));
        const summary = try handoffMessage(a, kind, "Prior work");
        try std.testing.expect(isNotice(summary));
        try std.testing.expect(isHandoff(try copyOrigin(a, summary, try messages.textMessage(a, "user", "Prior work"))));
        try std.testing.expectEqualStrings("Explain parser.zig", messages.latestUserText(&.{ human, note, summary }));
        var aw: std.Io.Writer.Allocating = .init(a);
        var s: std.json.Stringify = .{ .writer = &aw.writer };
        try writeWire(&s, note);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), origin_key) == null);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "Internal completion reminder") != null);
        if (kind == .interactions) try std.testing.expectEqualStrings("user_input", note.object.get("type").?.string);
    }
}
