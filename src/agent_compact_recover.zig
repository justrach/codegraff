//! Last-resort context recovery when compact() itself can't run.
//!
//! Split from agent_compact.zig for the 600-line ceiling: the summary path
//! owns history rewriting, this module owns what happens when the summary
//! request itself cannot run (overflow) or twice proves unusable. Re-exported
//! through agent_compact so existing call sites and tests keep compiling.

const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const main_mod = @import("main.zig");
const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const goal_flow = @import("goal_flow.zig");
const prompts = @import("prompts.zig");
const compact_cut = @import("compact_cut.zig");
const compact = @import("agent_compact.zig");
const prune = @import("compact_prune.zig");
const server_compact = @import("agent_server_compact.zig");

const emergencyCutIndex = compact_cut.emergencyCutIndex;

/// Last-resort context recovery when compact() itself can't run — typically
/// because the history already overflows the window, so the summarization
/// request overflows too and fails. Drops the oldest messages at a safe
/// boundary; returns the count dropped (0 if none). Conservatively reduce the
/// authoritative meter only by the locally measurable reclaimed tokens: hidden
/// server-side reasoning may make the true reduction larger, but must never let
/// a partial trim blind the next pre-send gate.
pub fn emergencyTrim(self: *Agent) usize {
    if (emergencyCutIndex(self.messages.items)) |cut| {
        const before_tokens = self.fullInputEstimateTokens();
        var fresh = std.json.Array.init(self.historyAlloc());
        for (self.messages.items[cut..]) |m| fresh.append(m) catch return 0;
        self.messages = fresh;
        self.reclaimMessages();
        self.goal_note_fp = 0; // trimmed history may have carried the goal note (#318)
        @import("history_gen.zig").note(self, .compaction); // and the run's checklist gate's pasted copies (#318)
        // No synthetic message exists here to hang the standing state on (unlike
        // compact()'s handoff), so it rides the next turn's one-shot slot. Only
        // when that slot is free: a queued /goal replace|clear note is the USER's
        // instruction and outranks the harness restating itself (#318).
        if (self.pending_goal_note == null)
            self.pending_goal_note = goal_flow.compactionSnapshot(self.arena, self) catch null;
        const after_tokens = self.fullInputEstimateTokens();
        compact.accountForReclaimedTokens(self, before_tokens -| after_tokens);
        @import("context_savings.zig").noteCompaction(before_tokens, after_tokens);
        return cut;
    }
    // #163: no clean user turn to cut at (a runaway tool loop). Don't wedge the
    // session — reclaim context by truncating the oldest tool outputs in place,
    // keeping every call/output pair valid. Nonzero = recovered. This too is a
    // rewrite: the stubbed outputs may include the last todo_write render the
    // suppressed run note points the model at (#318).
    if (compact.trimOldestToolOutputs(self) > 0) {
        @import("history_gen.zig").note(self, .compaction);
        if (self.pending_goal_note == null)
            self.pending_goal_note = goal_flow.compactionSnapshot(self.arena, self) catch null;
        return 1;
    }
    return 0;
}

/// Auto-compaction with recovery. compact() summarizes the whole history in
/// one request; once context overflows the window that request overflows too
/// and fails — historically swallowed silently, wedging the session so every
/// later turn failed at the same huge token count (issue #88). Surface the
/// failure and, when `trim_on_fail`, emergency-trim so the next turn has
/// room. Best-effort; never throws into the REPL loop.
pub fn repeatedOpaqueCompactionFailure(self: *Agent, err: anyerror) bool {
    const opaque_transport = err == error.ApiError and self.last_request_write_failed;
    if (opaque_transport)
        self.compact_transport_failures +|= 1
    else
        self.compact_transport_failures = 0;
    const threshold = self.provider.compactAt();
    const effective = self.effectiveContextTokens();
    const locally_over_window = self.provider.context > 0 and self.fullRequestEstimateTokens() >= self.provider.context;
    return opaque_transport and
        threshold > 0 and
        self.compact_transport_failures >= 2 and
        (self.provider.nearContextLimit(effective) or locally_over_window);
}

/// #379: two consecutive COMPLETED-but-unusable summaries (empty or truncated)
/// are provably not transport noise — the model, at this context size, is not
/// going to produce one, and without escalation the over-cap history is
/// re-shipped forever. Unlike compact_transport_failures this counter survives
/// a complete response; only a usable summary (or a trim) resets it.
pub fn repeatedEmptySummaryFailure(self: *Agent, err: anyerror) bool {
    const unusable = err == error.EmptySummary or err == error.IncompleteSummary;
    if (unusable) self.compact_summary_failures +|= 1 else self.compact_summary_failures = 0;
    const threshold = self.provider.compactAt();
    return unusable and threshold > 0 and
        self.compact_summary_failures >= 2 and
        self.effectiveContextTokens() >= threshold;
}

pub fn compactOrRecover(self: *Agent, trim_on_fail: bool) void {
    compactBeforeRequest(self, trim_on_fail) catch {}; // between-turn and explicit callers have no pending send
}

/// A new turn: the last one's pin latch and stall (#581, #706) no longer
/// apply. They are per unresolved turn, and clearing them only when a
/// compaction happened to run while history ended resolved left them set
/// into later turns: every compaction after the first silently skipped.
pub fn turnStarted(self: *Agent) void {
    resetPin(self);
    // REPL and ACP both get here before the ordinary pre-send gate, which
    // only opens *at* compactAt. The last sample is a cheap hint: don't
    // serialize normal histories or scan them on every tool-loop step.
    if (prune.nearPressure(self.last_context_tokens, self.provider.compactAt()))
        _ = prune.reduceRepeatedReads(self, self.approxTokens());
}

fn resetPin(self: *Agent) void {
    self.compact_pin_degraded = false;
    compact_cut.resetStall(&self.compact_stall);
}

/// True when this compaction is skipped because the current turn's pinned
/// suffix already proved over the keep budget (#581). Near the wall
/// (`trim_on_fail`) recovery runs regardless.
pub fn pinLatched(self: *Agent, trim_on_fail: bool) bool {
    if (compact_cut.lastIsResolved(self.messages.items)) resetPin(self);
    if (!self.compact_pin_degraded or trim_on_fail) return false;
    if (self.tracer) |tr| tr.note("compact", "skipped: this turn's pinned suffix is over the keep budget (#581); next turn or near the wall");
    return true;
}

/// Propagate terminal resolver failures from server compaction to the pending
/// provider request. DNS failure is independent of history size.
pub fn compactBeforeRequest(self: *Agent, trim_on_fail: bool) error{ ApiError, RunBudgetExhausted }!void {
    if (pinLatched(self, trim_on_fail)) return;
    if (@import("async_compact.zig").tryAdopt(self)) return;
    const has_opaque = @import("compaction_window.zig").latestBlob(self.messages.items) != null;
    const server_only = has_opaque or server_compact.serverOnlyFor(self);
    if (!server_only) {
        const threshold = self.provider.compactAt();
        const before = self.approxTokens();
        if (threshold > 0 and before >= threshold) {
            const saved = prune.pruneOldToolResults(self, prune.default_keep_recent_messages, prune.default_min_inline_bytes);
            if (saved > 0) {
                const after = self.last_context_tokens; // re-paired by the prune
                if (after < threshold - threshold / 10) {
                    @import("compaction_notice.zig").report(self, "deterministic tool-result prune stayed under compactAt", before, after, "");
                    return;
                }
            }
        } else if (!trim_on_fail and prune.reduceRepeatedReads(self, before) > 0) return;
    }
    // ADR 0259: first-party Responses routes compact only server-side, so they
    // never reach compact() (the client summary, or Clef's hook at its top).
    const result = if (server_only) server_compact.serverCompact(self, true) else self.compact();
    if (result) |_| {
        self.compact_transport_failures = 0;
        return;
    } else |err| {
        if (err == error.RunBudgetExhausted) return error.RunBudgetExhausted;
        if (@import("http.zig").dnsFailure(err)) return error.ApiError;
        switch (err) {
            error.Steered => {
                if (self.tracer) |tr| tr.note("steer", "preflight yielded to a follow-up; compact in the answer request");
                return; // not a failed summary: never trim or retry it
            },
            error.Interrupted => {
                self.compact_transport_failures = 0;
                return; // user hit Esc mid-compaction
            },
            error.CompactionOff => return, // explicit credit policy: preserve history without emergency trimming
            error.EmptySummary, error.IncompleteSummary, error.ActivePromptPinned => {}, // compact() already explained it
            else => {
                if (main_mod.json_mode)
                    self.emit(.{ .type = "error", .message = std.fmt.allocPrint(self.arena, "auto-compaction failed: {s}", .{@errorName(err)}) catch "auto-compaction failed" })
                else
                    self.say("[auto-compaction failed: {t}]\n", .{err}) catch {};
            },
        }
        if (has_opaque) return; // server failed: preserve its canonical window, never emergency-trim it
        const repeated_opaque_overflow = repeatedOpaqueCompactionFailure(self, err);
        const repeated_empty_summary = repeatedEmptySummaryFailure(self, err);
        // The caller's policy is computed before compact() makes its summary
        // request. Override it only for a concrete provider overflow rejection,
        // after two consecutive WriteFailed compaction attempts when the
        // effective meter is near 95% (or local bytes prove over-window), or
        // after two complete-but-unusable summaries while over compact@ (#379).
        // The first failure and ordinary transport outages preserve history.
        if (!trim_on_fail and !self.last_request_context_overflow and !repeated_opaque_overflow and !repeated_empty_summary) return;
        const dropped = self.emergencyTrim();
        if (dropped > 0) {
            self.compact_transport_failures = 0;
            self.compact_summary_failures = 0;
            // #445: a trim is the harsher half of the same boundary — the model
            // lost that history WITHOUT even a summary standing in for it, so
            // the transcript line is worth more here, not less. Hooked at this
            // call site rather than inside emergencyTrim() because the direct
            // emergencyTrim callers drive partially-initialized test agents.
            prompts.noteSessionCompacted(self, self.arena);
            @import("hot_context.zig").afterCompact(self);
            if (main_mod.json_mode)
                self.emit(.{ .type = "compact", .ok = true, .trimmed = dropped })
            else
                self.say("[context emergency-trimmed: dropped {d} old message(s) so the session can continue]\n", .{dropped}) catch {};
        } else if (!main_mod.json_mode) {
            self.say("[warning: context too large to compact and could not be trimmed safely]\n", .{}) catch {};
        }
    }
}

test "a pin latch set in one turn does not skip the next turn's compaction (#581)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, "claude-agent", .anthropic, "claude-sonnet-5-5");
    const batch = [_][]const u8{
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"read_file\",\"input\":{}}]}",
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":\"four files\"}]}",
    };
    // Turn 2: a compaction with an unread batch pinned over the keep budget
    // sets the latch. The turn ends on an answer, but no compaction runs
    // while history ends resolved, so nothing clears it there.
    for (batch) |m| try agent.messages.append(try std.json.parseFromSliceLeaky(Value, a, m, .{}));
    agent.compact_pin_degraded = true;
    try std.testing.expect(pinLatched(&agent, false));
    try std.testing.expect(!pinLatched(&agent, true)); // the wall always recovers
    // Turn 3 starts (agent_turn.run) and reads another batch: over the line again.
    turnStarted(&agent);
    try agent.messages.append(try std.json.parseFromSliceLeaky(Value, a, "{\"role\":\"user\",\"content\":\"next prompt\"}", .{}));
    for (batch) |m| try agent.messages.append(try std.json.parseFromSliceLeaky(Value, a, m, .{}));
    try std.testing.expect(!pinLatched(&agent, false));
}
