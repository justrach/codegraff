//! Phase-1 deterministic tool-result spilling/pruning before LLM compaction.
//!
//! Below compactAt, only duplicate or superseded reads qualify, and only under
//! pressure on a cold local history. At compactAt the broader ADR 0326 pass
//! can preview other large results. Both preserve calls, the latest turn and
//! unread results, and account for an actual rewrite exactly once.

const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const main_mod = @import("main.zig");
const Agent = @import("agent.zig").Agent;
const tool_handle = @import("tool_handle.zig");
const util = @import("util.zig");
const output_elide = @import("output_elide.zig");
const cut = @import("compact_cut.zig");
const repeated = @import("compact_repeated_reads.zig");

pub const default_keep_recent_messages: usize = 6;
pub const default_min_inline_bytes: usize = 4096;
pub const head_preview_bytes: usize = 512;
pub const tail_preview_bytes: usize = 256;

pub const isAlreadySpilled = repeated.isAlreadySpilled;

/// Build the compact deterministic digest for an oversized tool output.
/// Returns `null` if `body` is below `min_inline_bytes`, already spilled, or
/// if the digest would not shrink `body`.
pub fn formatPrunedDigest(arena: Allocator, body: []const u8, min_inline_bytes: usize) ?[]const u8 {
    return formatPrunedDigestWithGpa(arena, arena, body, min_inline_bytes);
}

/// 3-arena variant (`ResourceKernel.lean::prune_reclaim_zero_root_leak`):
/// `gpa` owns `tool_handle.shapeHint` JSON scanner scratch (freed immediately),
/// while `arena` (`agent.historyAlloc()`) owns the surviving digest slice.
pub fn formatPrunedDigestWithGpa(gpa: Allocator, arena: Allocator, body: []const u8, min_inline_bytes: usize) ?[]const u8 {
    if (body.len < min_inline_bytes) return null;
    if (isAlreadySpilled(body)) return null;
    var hint_arena = std.heap.ArenaAllocator.init(gpa);
    defer hint_arena.deinit();
    const hint = tool_handle.shapeHint(gpa, hint_arena.allocator(), body);
    const head = util.utf8Prefix(body, head_preview_bytes);
    const tail = output_elide.utf8Suffix(body, tail_preview_bytes);
    const digest = if (hint.len > 0)
        std.fmt.allocPrint(
            arena,
            "[{s}]\n{s}\n...\n{s}\n[compaction-pruned: {d} bytes -> preview; re-read if exact middle bytes needed]",
            .{ hint, head, tail, body.len },
        ) catch return null
    else
        std.fmt.allocPrint(
            arena,
            "{s}\n...\n{s}\n[compaction-pruned: {d} bytes -> preview; re-read if exact middle bytes needed]",
            .{ head, tail, body.len },
        ) catch return null;
    if (digest.len >= body.len) return null;
    return digest;
}

fn pruneBodyInPlace(gpa: Allocator, arena: Allocator, slot: *Value, min_inline_bytes: usize) usize {
    if (slot.* != .string) return 0;
    const orig = slot.string;
    const digest = formatPrunedDigestWithGpa(gpa, arena, orig, min_inline_bytes) orelse return 0;
    const saved = orig.len - digest.len;
    slot.* = .{ .string = digest };
    return saved;
}

fn pruneMessage(gpa: Allocator, arena: Allocator, msg: *Value, min_inline_bytes: usize) usize {
    if (msg.* != .object) return 0;
    var reclaimed: usize = 0;

    // Responses wire: {"type": "function_call_output", "output": "..."}
    if (msg.object.get("type")) |t| {
        if (t == .string and std.mem.eql(u8, t.string, "function_call_output")) {
            if (msg.object.getPtr("output")) |out_ptr| {
                reclaimed += pruneBodyInPlace(gpa, arena, out_ptr, min_inline_bytes);
            }
            return reclaimed;
        }
    }

    const role_val = msg.object.get("role") orelse return 0;
    if (role_val != .string) return 0;

    // OpenAI chat wire: {"role": "tool", "content": "..."}
    if (std.mem.eql(u8, role_val.string, "tool")) {
        if (msg.object.getPtr("content")) |content_ptr| {
            reclaimed += pruneBodyInPlace(gpa, arena, content_ptr, min_inline_bytes);
        }
        return reclaimed;
    }

    // Anthropic wire: {"role": "user", "content": [{"type": "tool_result", "content": "..."}]}
    if (std.mem.eql(u8, role_val.string, "user")) {
        const content_ptr = msg.object.getPtr("content") orelse return 0;
        if (content_ptr.* != .array) return 0;
        for (content_ptr.array.items) |*block| {
            if (block.* != .object) continue;
            const btype = block.object.get("type") orelse continue;
            if (btype != .string or !std.mem.eql(u8, btype.string, "tool_result")) continue;
            const bcontent = block.object.getPtr("content") orelse continue;
            if (bcontent.* == .string) {
                reclaimed += pruneBodyInPlace(gpa, arena, bcontent, min_inline_bytes);
            } else if (bcontent.* == .array) {
                for (bcontent.array.items) |*sub| {
                    if (sub.* != .object) continue;
                    const stype = sub.object.get("type") orelse continue;
                    if (stype != .string or !std.mem.eql(u8, stype.string, "text")) continue;
                    if (sub.object.getPtr("text")) |tptr| {
                        reclaimed += pruneBodyInPlace(gpa, arena, tptr, min_inline_bytes);
                    }
                }
            }
        }
    }

    return reclaimed;
}

fn protectedCut(items: []const Value, keep: usize) usize {
    const tail = items.len -| keep;
    if (tail == 0) return 0;
    const tool = @import("tool_spill.zig");
    // A steer can follow an unread batch before its first send. Look behind
    // trailing prompts as well as protecting the latest clean turn itself.
    var end = items.len;
    while (end > 0 and cut.cleanUserTurn(items[end - 1])) end -= 1;
    var cutoff = @min(tail, cut.turnOpeningUserIndex(items) orelse tail);
    if (cut.unreadToolBatch(items[0..end])) |batch| {
        // Legacy histories with orphan outputs have no requesting model
        // turn to pin. Keep the existing fixed-tail policy for those.
        if (!tool.isToolOutputMsg(items[batch])) {
            cutoff = @min(cutoff, batch);
        } else if (end == items.len) return tail;
    }
    return cutoff;
}

fn account(agent: *Agent, saved: usize) usize {
    if (saved == 0) return 0;
    // Re-pair the current local input with the existing server-only delta.
    // ADR 0371: one generation invalidates chains, backoff and stale meters.
    agent.rebaseContextMeter();
    @import("history_gen.zig").note(agent, .compaction);
    if (main_mod.g_session_arena != null) agent.reclaimMessages();
    @import("turn_lifecycle.zig").reclaimed(agent, saved);
    return saved;
}

/// Integer-only guard: ordinary turns need neither a history walk nor a new
/// serialization. Use the provider's configured boundary, not the raw window.
pub fn nearPressure(used: u64, at: u64) bool {
    return at != 0 and used >= at - at / 5 and used < at;
}

/// At 80% fold identical >=8 KiB reads; at 90% include >=4 KiB repeats
/// and earlier whole-file versions superseded at the same absolute path.
/// Smaller exact read_file repeats must together save a meaningful share
/// of the configured budget after marker overhead, up to the same 8/4 KiB.
/// Never perturb a warm prefix, a transaction, or a server-owned window to
/// make speculative room. This pass cannot initiate a model request.
pub fn reduceRepeatedReads(agent: *Agent, used: u64) usize {
    const at = agent.provider.compactAt();
    if (!nearPressure(used, at) or agent.messages.items.len <= default_keep_recent_messages) return 0;
    if (agent.last_cache_read != 0 or agent.codex_prev_id != null or agent.ix_chain.id() != null or
        agent.message_mutation_arena != null or agent.compaction_request or agent.server_compaction_request or
        @import("agent_server_compact.zig").serverOnlyFor(agent) or
        @import("compaction_window.zig").latestBlob(agent.messages.items) != null or
        @import("cache_fork.zig").warm(agent)) return 0;
    const items = agent.messages.items;
    const cutoff = protectedCut(items, default_keep_recent_messages);
    if (cutoff == 0) return 0;
    const tier: usize = if (used >= at - at / 10) 1 else 2;
    const min_bytes = tier * default_min_inline_bytes;
    // At ~4 bytes/token, at/10 bytes buys back a quarter of a 10% pressure
    // band. Require twice that at 80%, with 2/1 KiB minima on tiny windows.
    const net_base: usize = @intCast(@min(default_min_inline_bytes, @max(1024, at / 10)));
    var copies = repeated.olderCopiesWithNetFloor(agent.gpa, items, cutoff, min_bytes, tier * net_base) catch return 0;
    defer copies.deinit(agent.gpa);
    var saved: usize = 0;
    for (copies.items) |slot| {
        if (slot.string.len >= min_bytes) {
            saved += pruneBodyInPlace(agent.gpa, agent.historyAlloc(), slot, min_bytes);
        } else if (slot.string.len > repeated.duplicate_note.len) {
            saved += slot.string.len - repeated.duplicate_note.len;
            slot.* = .{ .string = repeated.duplicate_note };
        }
    }
    if (saved == 0) return 0;
    _ = account(agent, saved);
    @import("context_savings.zig").notePrune(saved, .repeated_reads);
    @import("context_savings.zig").noteCompaction(used, agent.last_context_tokens);
    return saved;
}

/// ADR 0326: at the compaction line, preview large old tool results even if
/// unique. Never prune a canonical window or replace a first-party server cut.
pub fn pruneOldToolResults(agent: *Agent, keep_recent_messages: usize, min_inline_bytes: usize) usize {
    if (@import("agent_server_compact.zig").serverOnlyFor(agent)) return 0;
    return prunePlainHistory(agent, keep_recent_messages, min_inline_bytes);
}

/// A seat switch has expanded foreign ciphertext into plain local history.
/// Settle that history before the planner's first request, even when future
/// requests on that seat compact server-side. Never edit a remaining blob.
pub fn settleExpandedHistory(agent: *Agent) usize {
    return prunePlainHistory(agent, default_keep_recent_messages, default_min_inline_bytes);
}

fn prunePlainHistory(agent: *Agent, keep_recent_messages: usize, min_inline_bytes: usize) usize {
    const items = agent.messages.items;
    if (items.len <= keep_recent_messages or @import("compaction_window.zig").latestBlob(items) != null) return 0;
    const cutoff = protectedCut(items, keep_recent_messages);
    const threshold = if (min_inline_bytes == 0) default_min_inline_bytes else min_inline_bytes;
    const hist_alloc = agent.historyAlloc();
    var reclaimed: usize = 0;
    for (items[0..cutoff]) |*msg| {
        reclaimed += pruneMessage(agent.gpa, hist_alloc, msg, threshold);
    }
    @import("context_savings.zig").notePrune(reclaimed, .other);
    return account(agent, reclaimed);
}

fn testAgentFixture(arena: Allocator) Agent {
    return .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = "test", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "test", .context = 100_000 },
        .messages = .init(arena),
        .sub = false,
        .label = "test",
        .out = null,
    };
}

test "compact_prune: recent messages within keep_recent_messages are never touched" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var agent = testAgentFixture(arena);
    const big = try arena.alloc(u8, 6000);
    @memset(big, 'A');
    for (0..6) |i| {
        const id = try std.fmt.allocPrint(arena, "c{d}", .{i});
        try agent.messages.append(try @import("messages.zig").toolResultMessage(arena, .openai, id, big, false));
    }
    const before_tokens = agent.approxTokens();
    const reclaimed = pruneOldToolResults(&agent, 6, 4096);
    try std.testing.expectEqual(@as(usize, 0), reclaimed);
    try std.testing.expectEqual(before_tokens, agent.approxTokens());
    for (agent.messages.items) |m| {
        try std.testing.expectEqual(@as(usize, 6000), m.object.get("content").?.string.len);
    }
}

test "compact_prune: already-spilled handles and small (< 4096 B) tool results are untouched" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var agent = testAgentFixture(arena);
    const small = try arena.alloc(u8, 2048);
    @memset(small, 's');
    const spilled_pad = try arena.alloc(u8, 4500);
    @memset(spilled_pad, 'p');
    const spilled_prefix = try std.fmt.allocPrint(arena, "[tool output spilled to .graff/tool-results/run/out-1.txt]\n{s}", .{spilled_pad});
    const spilled_short = try std.fmt.allocPrint(arena, "[spilled 12000 bytes]\n{s}", .{spilled_pad});
    try agent.messages.append(try @import("messages.zig").toolResultMessage(arena, .openai, "c1", small, false));
    try agent.messages.append(try @import("messages.zig").toolResultMessage(arena, .openai, "c2", spilled_prefix, false));
    try agent.messages.append(try @import("messages.zig").toolResultMessage(arena, .openai, "c3", spilled_short, false));
    for (0..6) |_| try agent.messages.append(try @import("messages.zig").textMessage(arena, "user", "recent turn"));
    const reclaimed = pruneOldToolResults(&agent, 6, 4096);
    try std.testing.expectEqual(@as(usize, 0), reclaimed);
    try std.testing.expectEqualStrings(small, agent.messages.items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings(spilled_prefix, agent.messages.items[1].object.get("content").?.string);
    try std.testing.expectEqualStrings(spilled_short, agent.messages.items[2].object.get("content").?.string);
}

test "compact_prune: oversized older tool results (>= 4096 B) are compacted with head, tail, and shape hint, reducing approxTokens()" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var agent = testAgentFixture(arena);
    var json_buf: std.ArrayList(u8) = .empty;
    try json_buf.appendSlice(arena, "{\"status\":\"ok\",\"alpha\":1,\"beta\":\"HEAD_MARKER_");
    try json_buf.appendNTimes(arena, 'x', 5000);
    try json_buf.appendSlice(arena, "_TAIL_MARKER\"}");
    const big_json = json_buf.items;
    try std.testing.expect(big_json.len >= 4096);
    try agent.messages.append(try @import("messages.zig").toolResultMessage(arena, .openai, "old_openai", big_json, false));
    var anth_blocks = std.json.Array.init(arena);
    try anth_blocks.append(try @import("messages.zig").toolResultMessage(arena, .anthropic, "old_anth", big_json, false));
    var anth_user: std.json.ObjectMap = .empty;
    try anth_user.put(arena, "role", .{ .string = "user" });
    try anth_user.put(arena, "content", .{ .array = anth_blocks });
    try agent.messages.append(.{ .object = anth_user });
    for (0..6) |_| try agent.messages.append(try @import("messages.zig").textMessage(arena, "user", "recent"));
    const before_tokens = agent.approxTokens();
    const reclaimed = pruneOldToolResults(&agent, 6, 4096);
    try std.testing.expect(reclaimed > 8000);
    try std.testing.expect(agent.approxTokens() < before_tokens);
    const pruned_openai = agent.messages.items[0].object.get("content").?.string;
    try std.testing.expect(std.mem.indexOf(u8, pruned_openai, "JSON object, top-level keys: status, alpha, beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, pruned_openai, "HEAD_MARKER_") != null);
    try std.testing.expect(std.mem.indexOf(u8, pruned_openai, "_TAIL_MARKER\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, pruned_openai, "[compaction-pruned: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, pruned_openai, " bytes -> preview; re-read if exact middle bytes needed]") != null);
    const pruned_anth = agent.messages.items[1].object.get("content").?.array.items[0].object.get("content").?.string;
    try std.testing.expectEqualStrings(pruned_openai, pruned_anth);
    try std.testing.expectEqual(@as(usize, 0), pruneOldToolResults(&agent, 6, 4096));
}

fn testRead(agent: *Agent, body: []const u8) !void {
    const a = agent.arena;
    const call = try std.json.parseFromSliceLeaky(Value, a,
        \\{"role":"assistant","tool_calls":[{"id":"r","type":"function","function":{"name":"read_file","arguments":"{}"}}]}
    , .{});
    try agent.messages.append(call);
    try agent.messages.append(try @import("messages.zig").toolResultMessage(a, .openai, "r", body, false));
}

fn pressureFixture(a: Allocator) !Agent {
    const messages = @import("messages.zig");
    var agent = testAgentFixture(a);
    const large = try a.alloc(u8, 12_000);
    @memset(large, 'a');
    const changed = try a.dupe(u8, large);
    changed[6_000] = 'b'; // identical head, tail and length, different file
    try agent.messages.append(try messages.textMessage(a, "user", "Check this file"));
    try testRead(&agent, large);
    try testRead(&agent, large[0..6000]);
    try testRead(&agent, changed);
    try agent.messages.append(try messages.textMessage(a, "assistant", "Decision: use the local copy"));
    try agent.messages.append(try messages.textMessage(a, "user", "Correction: use the original"));
    try testRead(&agent, large);
    try testRead(&agent, large[0..6000]);
    try agent.messages.append(try messages.textMessage(a, "assistant", "Done"));
    try agent.messages.append(try messages.textMessage(a, "user", "Continue"));
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    return agent;
}

fn content(agent: *const Agent, i: usize) []const u8 {
    return agent.messages.items[i].object.get("content").?.string;
}

test "compact_prune: auto and live turn start progressively fold only exact repeats and report real savings once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var agent = try pressureFixture(arena.allocator());
    const at = agent.provider.compactAt();
    const lifecycle = @import("turn_lifecycle.zig");
    const Probe = struct {
        count: usize = 0,
        bytes: usize = 0,
        fn observe(ctx: *anyopaque, event: lifecycle.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (event == .reclaimed) {
                self.count += 1;
                self.bytes += event.reclaimed;
            }
        }
    };
    var probe: Probe = .{};
    const previous = lifecycle.install(.{ .owner = &agent, .ctx = &probe, .notify = Probe.observe });
    defer _ = lifecycle.install(previous);
    agent.presend_context_tokens = 1;
    agent.last_context_tokens = at - at / 5 - 1;
    try std.testing.expect(!agent.autoCompact(std.testing.io));
    try std.testing.expectEqual(@as(u32, 0), agent.history_rewrites);
    try std.testing.expectEqual(@as(u64, 1), agent.presend_context_tokens);
    agent.last_context_tokens += 1;
    const hidden = agent.last_context_tokens - agent.context_local_tokens;
    try std.testing.expect(agent.autoCompact(std.testing.io));
    try std.testing.expect(isAlreadySpilled(content(&agent, 2)));
    try std.testing.expectEqual(@as(usize, 6000), content(&agent, 4).len);
    try std.testing.expectEqual(@as(u64, 0), agent.presend_context_tokens);
    try std.testing.expectEqual(agent.fullRequestEstimateTokens() + hidden, agent.effectiveContextTokens());
    try std.testing.expectEqual(@as(usize, 12_000) - content(&agent, 2).len, probe.bytes);

    agent.last_context_tokens = at - at / 20;
    @import("agent_compact_recover.zig").turnStarted(&agent);
    try std.testing.expect(isAlreadySpilled(content(&agent, 4)));
    try std.testing.expectEqual(@as(usize, 12_000), content(&agent, 6).len);
    try std.testing.expectEqual(@as(u8, 'b'), content(&agent, 6)[6000]);
    try std.testing.expectEqualStrings("Decision: use the local copy", content(&agent, 7));
    try std.testing.expectEqualStrings("Correction: use the original", content(&agent, 8));
    try std.testing.expectEqual(@as(usize, 12_000), content(&agent, 10).len);
    try std.testing.expectEqual(@as(usize, 6000), content(&agent, 12).len);
    try std.testing.expect(!agent.autoCompact(std.testing.io));
    try std.testing.expectEqual(@as(u32, 2), agent.history_rewrites);
    try std.testing.expectEqual(@as(usize, 2), probe.count);
    try std.testing.expectEqual(@as(usize, 18_000) - content(&agent, 2).len - content(&agent, 4).len, probe.bytes);
}

test "compact_prune: warm caches, chains, opaque history and server-only routes stay byte-identical" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var agent = try pressureFixture(a);
    agent.last_context_tokens = agent.provider.compactAt() - 10_000; // room for a cache-preserving fork
    agent.last_cache_read = 200;
    try std.testing.expect(!agent.autoCompact(std.testing.io));
    try std.testing.expectEqual(@as(u64, 200), agent.last_cache_read);
    agent.last_cache_read = 0;
    agent.codex_prev_id = "anchored";
    try std.testing.expect(!agent.autoCompact(std.testing.io));
    agent.codex_prev_id = null;
    agent.request_started = std.Io.Timestamp.now(std.testing.io, .awake);
    try std.testing.expect(@import("cache_fork.zig").warm(&agent));
    try std.testing.expect(!agent.autoCompact(std.testing.io));
    agent.request_started = null;
    const server = @import("agent_server_compact.zig");
    const old = server.g_server_compact_override;
    defer server.g_server_compact_override = old;
    server.g_server_compact_override = true;
    agent.provider.kind = .responses;
    agent.provider.id = "openai";
    agent.provider.model = "gpt-6-astra";
    try std.testing.expect(server.serverOnlyFor(&agent));
    try std.testing.expect(!agent.autoCompact(std.testing.io));
    try std.testing.expectEqual(@as(usize, 0), pruneOldToolResults(&agent, 6, 4096));
    server.g_server_compact_override = false;
    try agent.messages.append(try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"compaction","encrypted_content":"state"}
    , .{}));
    try std.testing.expectEqual(@as(usize, 0), reduceRepeatedReads(&agent, agent.last_context_tokens));
    try std.testing.expectEqual(@as(usize, 0), pruneOldToolResults(&agent, 6, 4096));
    try std.testing.expectEqual(@as(u32, 0), agent.history_rewrites);
    try std.testing.expectEqualStrings(content(&agent, 10), content(&agent, 2));
}

test "compact_prune: preflight can finish under pressure without making a summary request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var agent = try pressureFixture(arena.allocator());
    agent.last_context_tokens = agent.provider.compactAt() - 1;
    try @import("agent_compact_recover.zig").compactBeforeRequest(&agent, false);
    try std.testing.expectEqual(@as(u32, 1), agent.history_rewrites);
    try std.testing.expect(isAlreadySpilled(content(&agent, 2)));
    try std.testing.expect(isAlreadySpilled(content(&agent, 4)));
    try std.testing.expectEqual(@as(usize, 12_000), content(&agent, 6).len);
    try std.testing.expectEqual(@as(usize, 15), agent.messages.items.len);
}

test "compact_prune: protect a full turn and an unread parallel batch longer than the recent tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = @import("messages.zig");
    var agent = testAgentFixture(a);
    const big = try a.alloc(u8, 10_000);
    @memset(big, 'x');
    try agent.messages.append(try messages.textMessage(a, "user", "Work in progress"));
    for (0..6) |_| try testRead(&agent, big);
    try std.testing.expectEqual(@as(usize, 0), reduceRepeatedReads(&agent, agent.provider.compactAt() - 1));
    try std.testing.expectEqual(@as(usize, 0), pruneOldToolResults(&agent, 6, 4096));
    // Even a steer immediately after a large batch does not make it read.
    for (0..9) |_| try agent.messages.append(try messages.toolResultMessage(a, .openai, "r", big, false));
    try agent.messages.append(try messages.textMessage(a, "user", "Actually, stop here"));
    try std.testing.expect(pruneOldToolResults(&agent, 6, 4096) > 0);
    for (12..22) |i| try std.testing.expectEqualStrings(big, content(&agent, i));
}

fn windowFixture(a: Allocator, windows: usize) !Agent {
    const messages = @import("messages.zig");
    var agent = testAgentFixture(a);
    // Two passes through distinct 64-line windows. The second is still active.
    for (0..2) |pass| {
        try agent.messages.append(try messages.textMessage(a, "user", if (pass == 0) "Inspect" else "Verify"));
        for (0..windows) |window| {
            const id = try std.fmt.allocPrint(a, "r{d}-{d}", .{ pass, window });
            const args = try std.json.Stringify.valueAlloc(a, .{ .path = "source.zig", .start_line = window * 64 + 1, .end_line = (window + 1) * 64 }, .{});
            const call = try std.json.parseFromSliceLeaky(Value, a,
                \\{"role":"assistant","tool_calls":[{"id":"","type":"function","function":{"name":"read_file","arguments":""}}]}
            , .{});
            const tool = call.object.get("tool_calls").?.array.items[0];
            tool.object.getPtr("id").?.* = .{ .string = id };
            tool.object.get("function").?.object.getPtr("arguments").?.* = .{ .string = args };
            try agent.messages.append(call);
            const body = try a.dupe(u8, &util.repeatBytes("const example = 0; // value: 00\n", 64));
            body[30] = @intCast('0' + window);
            try agent.messages.append(try messages.toolResultMessage(a, .openai, id, body, false));
        }
        try agent.messages.append(try messages.textMessage(a, "assistant", "Done"));
    }
    return agent;
}

test "compact_prune: small windows adapt only the net duplicate budget at the configured pressure tiers" {
    const provider = @import("provider.zig");
    const prior = provider.g_compact_pct_override;
    defer provider.g_compact_pct_override = prior;
    provider.g_compact_pct_override = 80;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var agent = try windowFixture(a, 2);
    // Only the first window repeats. Its raw 2048 bytes clear 2000, but
    // its net savings do not, even in the higher pressure tier.
    const changed = try a.dupe(u8, content(&agent, 10));
    changed[1000] = 'X';
    agent.messages.items[10].object.getPtr("content").?.* = .{ .string = changed };
    const original = content(&agent, 4);
    const latest = try std.json.Stringify.valueAlloc(a, agent.messages.items[6..], .{});
    agent.provider.context = 25_000;
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, agent.provider.compactAt() - 1));

    // Lowering compact-at, not changing the model, makes the same saving
    // material at 90%. A warm prefix still prevents the rewrite.
    provider.g_compact_pct_override = 60;
    const at = agent.provider.compactAt();
    const high = at - at / 10;
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.last_context_tokens = high;
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, high - 1));
    agent.last_cache_read = 1;
    try std.testing.expect(!agent.autoCompact(std.testing.io));
    agent.last_cache_read = 0;
    try std.testing.expectEqual(0, agent.history_rewrites);
    try std.testing.expect(agent.autoCompact(std.testing.io));
    try std.testing.expectEqualStrings(repeated.duplicate_note, content(&agent, 2));
    try std.testing.expectEqualStrings(original, content(&agent, 4));
    try std.testing.expectEqualStrings(latest, try std.json.Stringify.valueAlloc(a, agent.messages.items[6..], .{}));
    try std.testing.expect(agent.approxTokens() < high);
    try std.testing.expect(!agent.autoCompact(std.testing.io));
    try std.testing.expectEqual(1, agent.history_rewrites);
}

test "compact_prune: small windows keep a minimum net saving at 80% and never fold early" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var agent = try windowFixture(arena.allocator(), 2);
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, agent.provider.compactAt() - 1));
    agent.provider.context = 8_000;
    const at = agent.provider.compactAt();
    const low = at - at / 5;
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, low - 1));
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, at));
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.last_context_tokens = low;
    try std.testing.expectEqual(2 * (2048 - repeated.duplicate_note.len), reduceRepeatedReads(&agent, low));

    // Two 1 KiB copies fall short of the 2 KiB floor after marker cost.
    agent = try windowFixture(arena.allocator(), 2);
    agent.provider.context = 8_000;
    for ([_]usize{ 2, 4, 8, 10 }) |i| {
        const slot = agent.messages.items[i].object.getPtr("content").?;
        slot.string = slot.string[0..1024];
    }
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.last_context_tokens = at - 1;
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, low));
    try std.testing.expectEqual(0, agent.history_rewrites);
    try std.testing.expectEqual(2 * (1024 - repeated.duplicate_note.len), reduceRepeatedReads(&agent, at - 1));
    try std.testing.expectEqual(1, agent.history_rewrites);
}

test "compact_prune: cold repeated 2 KiB windows shrink serialized history and the context meter once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const savings = @import("context_savings.zig");
    const serializedLen = @import("context_tokens.zig").serializedLen;
    var agent = try windowFixture(a, 8);
    const before = serializedLen(Value{ .array = agent.messages });
    const suffix = try std.json.Stringify.valueAlloc(a, agent.messages.items[18..], .{});
    const at = agent.provider.compactAt();
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.last_context_tokens = at - at / 5;
    const used = agent.approxTokens();
    agent.last_cache_read = 1;
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, used));
    agent.last_cache_read = 0;
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, used - 1));
    const prior = savings.snap(std.testing.io).compactedTokens;
    const saved = reduceRepeatedReads(&agent, used);
    const after = serializedLen(Value{ .array = agent.messages });
    // JSON escapes each newline; the lifecycle event counts raw body bytes.
    try std.testing.expectEqual(8 * (2048 - repeated.duplicate_note.len), saved);
    try std.testing.expectEqual(saved + 8 * 64, before - after);
    try std.testing.expectEqual((before - after) / 4, used - agent.approxTokens());
    try std.testing.expectEqualStrings(suffix, try std.json.Stringify.valueAlloc(a, agent.messages.items[18..], .{}));
    for (0..8) |window| {
        const item = agent.messages.items[2 + 2 * window];
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "r0-{d}", .{window}), item.object.get("tool_call_id").?.string);
        try std.testing.expectEqualStrings(repeated.duplicate_note, item.object.get("content").?.string);
    }
    try std.testing.expectEqual(0, reduceRepeatedReads(&agent, at - 1));
    try std.testing.expectEqual(1, agent.history_rewrites);
    try std.testing.expectEqual(prior + (used - agent.approxTokens()), savings.snap(std.testing.io).compactedTokens);
}
