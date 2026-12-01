//! #391 — the Agent side of the pre-compaction note: the gate evaluated
//! against a live agent, the one bounded model call, and the system-prompt
//! refresh that makes the note visible to the very next request.
//!
//! Split from compact_note.zig for the same reason playbook_glue.zig is split
//! from playbook.zig: the store stays a leaf over std/util/phase_budget, so
//! prompts.zig can compose it into the ROOT system prompt without dragging
//! the Agent type into the prompt funnel.
//!
//! THE CALL IS THE COMPACTION'S OWN. It runs on the root's provider (the
//! history it reads is in that wire format), is never run as a turn so it
//! cannot fan out, and sets `compaction_request` — which bounds the reply,
//! drops reasoning effort to low on the Responses wire, charges the call to
//! `CallKind.compaction`, and, load-bearing here, disables the in-request
//! overflow recovery that would otherwise let a note turn recurse back into
//! emergencyTrim mid-compaction (agent_overflow.applyOverflowRecovery's
//! `compaction_request` early-out).
//! When compaction forks the conversation (ADR 0220, cache_fork.zig) it keeps
//! the root's tools and system prompt, so it reads the history from the
//! prompt cache; the persona then leads the instruction instead.
//!
//! IT IS TRANSACTIONAL. The note request runs against a container-deep clone
//! of history in a throwaway arena, exactly as compact() builds its summary
//! request, so send-time normalization cannot touch the live conversation. If
//! anything at all fails — the clone, the request, an empty reply, an
//! unwritable store — the function returns a named skip and compaction
//! proceeds untouched. Losing a note is much cheaper than wedging a session.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Agent = @import("agent.zig").Agent;
const agent_compact = @import("agent_compact.zig");
const cache_fork = @import("cache_fork.zig");
const compact_note = @import("compact_note.zig");
const main_mod = @import("main.zig");
const phase_budget = @import("phase_budget.zig");
const playbook_glue = @import("playbook_glue.zig");
const prompts = @import("prompts.zig");
const textMessage = @import("messages.zig").textMessage;
const title = @import("title.zig");

pub const Decision = compact_note.Decision;

/// The cheap half of the gate, over a live agent. Never serializes history:
/// a worker, a session-less scratch agent, an already-noted generation and an
/// exhausted budget are all answered before anything measures context.
pub fn gateCalls(self: *const Agent) Decision {
    return compact_note.decideCalls(.{
        .sub = self.sub,
        .session_name = self.session_name,
        .history_rewrites = self.history_rewrites,
        .last_written = self.precompact_note_gen,
        .cap = phase_budget.capOf(self.run_budget),
        .remaining = phase_budget.remainingOf(self.run_budget),
    });
}

/// The context half of the gate, read off the live agent. Serializes history
/// (effectiveContextTokens), so it runs only after gateCalls has cleared.
///
/// `last_request_context_overflow` and `nearContextLimit` are the two signals
/// that separate a PLANNED rollover from a rescue, and they are the same two
/// compactOrRecover itself uses to decide whether it may trim destructively.
/// Reading the same signals is deliberate: the note fires exactly when
/// compaction is a scheduled event and never when it is damage control.
pub fn contextOf(self: *Agent) compact_note.Context {
    const effective = self.effectiveContextTokens();
    return .{
        .window_tokens = self.provider.context,
        .effective_tokens = effective,
        .over_window_rejection = self.last_request_context_overflow,
        .near_limit = self.provider.nearContextLimit(effective),
    };
}

/// Write one note to self, if this is a moment that deserves one. Returns the
/// decision so a caller (and a test) can see WHICH refusal happened rather
/// than only that nothing was written. Never throws: every failure below is a
/// skip, because the caller is compaction and compaction must still run.
pub fn maybeWrite(self: *Agent) Decision {
    const cheap = gateCalls(self);
    if (cheap != .fire) return cheap;
    const room = compact_note.decideContext(contextOf(self));
    if (room != .fire) return room;

    // Latch the generation BEFORE the call. A note turn that fails has still
    // spent one, and re-buying it on every retried compaction of the same
    // unchanged history is exactly the runaway #379 taught us to avoid — an
    // over-cap session compacts in a loop, and each lap would cost a note.
    self.precompact_note_gen = self.history_rewrites;
    const reply = askModel(self) orelse return .skip_failed;
    if (!compact_note.record(self.io, self.arena, self.session_name, self.history_rewrites, reply))
        return .skip_failed;
    // The very next request is compaction's summary, which carries the note.
    // A fork keeps the prompt the conversation was cached under instead, and
    // compact() publishes once its summary is done (ADR 0220).
    if (!cache_fork.shares()) publish(self);
    if (!main_mod.json_mode) self.say("  📝 wrote a pre-compaction note to self ({d} chars)\n", .{reply.len}) catch {};
    if (self.tracer) |tr| tr.note("compact", "wrote a pre-compaction note to self (#391)");
    return .fire;
}

/// The note is in the SYSTEM prompt, beside HARD CONSTRAINTS, so it has to
/// be re-composed to reach the next request — the same refresh a mid-session
/// `/never` performs, and for the same reason.
pub fn publish(self: *Agent) void {
    prompts.armCompactNotes(self.session_name);
    @import("prompt_cache_hud.zig").noteBust(.compact);
    playbook_glue.refreshRoot(self, self.arena);
}

/// The bounded turn. Mirrors playbook_reflect.askModel — a throwaway agent in
/// its own arena — but on the ROOT's provider and over a clone of the ROOT's
/// history, because a note about work in flight can only be written by
/// something that can still see the work.
fn askModel(self: *Agent) ?[]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fork = cache_fork.shares(); // ADR 0220: the root's exact prefix, persona in the ask
    var messages = @import("compaction_input.zig").noteInput(arena, self.messages.items, fork) catch return null;
    const ask = if (fork) std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ compact_note.persona, compact_note.instruction }) catch return null else compact_note.instruction;
    messages.append(textMessage(arena, "user", ask) catch return null) catch return null;
    var agent: Agent = .{
        .gpa = self.gpa,
        .arena = arena,
        .io = self.io,
        .client = self.client,
        .provider = self.provider,
        .messages = messages,
        .sub = true, // never touches stdout or the root's state
        .label = "note",
        .out = null,
        .tracer = self.tracer,
        .registry = self.registry,
        .run_budget = self.run_budget,
        .reasoning = self.reasoning,
        .fast = self.fast, // a speed change would miss the cached prefix
        .service_tier = self.service_tier,
        .cap_new = self.cap_new,
        .sys_base = self.sys_base,
        .stream_quiet = true,
        .compaction_request = true, // bounded reply, low effort, no recursive recovery
        .message_mutation_arena = arena,
        .sys_override = if (fork) self.systemPrompt() else compact_note.persona,
    };
    defer agent.tools_used.deinit(self.gpa);
    const root = agent.request(cache_fork.tools(self, fork)) catch return null;
    const text = std.mem.trim(u8, title.assistantText(self.provider.kind, root), " \t\r\n");
    if (compact_note.isEmptyReply(text)) return null;
    return self.arena.dupe(u8, text) catch null;
}

test {
    _ = @import("compact_note_glue_tests.zig");
}
