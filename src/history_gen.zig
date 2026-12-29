//! ADR 0371: two kinds of in-place history change, counted apart.
//!
//! `Agent.history_rewrites` is the compaction generation: a compaction, trim,
//! deterministic tool-result prune or opaque-state restore summarized,
//! dropped, shortened or replaced earlier history.
//! Its readers need exactly that: the compaction backoff (#1686), the
//! pre-compaction note's generation (#391), the run checklist's re-carry
//! (#318), the playbook's never-compacted check, and claude-agent's
//! "compacted or trimmed" restart.
//!
//! `Agent.history_edits` counts every other in-place edit of built history,
//! such as hosted tool-search items stripped off another route (#1907).
//! Nothing was summarized, so none of the readers above may treat it as a
//! compaction. Orchestrator directives used to be edited in place too, and
//! that bump held the next real compaction and restarted claude-agent every
//! turn; they are now retired by appending (orchestrator_turn), which edits
//! nothing.
//!
//! A reader that only cares whether any byte already sent may have changed
//! (the codex `previous_response_id` chain) reads `generation`. claude-agent
//! compares a hash of the messages it already holds, so it needs no counter
//! for edits.

const Agent = @import("agent.zig").Agent;

pub const Cause = enum {
    /// Summarized, dropped or replaced earlier history (compaction, trim,
    /// restoring opaque compaction state).
    compaction,
    /// Rewrote or removed messages without compacting anything.
    edit,
};

pub fn note(self: *Agent, cause: Cause) void {
    switch (cause) {
        .compaction => {
            self.history_rewrites +%= 1;
            @import("async_compact.zig").invalidate(self);
            // The directive's meter measured the uncut history; the next
            // pre-send gate measures again (in-request recovery included).
            self.presend_context_tokens = 0;
        },
        .edit => self.history_edits +%= 1,
    }
}

/// Changes on every compaction and every edit.
pub fn generation(self: *const Agent) u32 {
    return self.history_rewrites +% self.history_edits;
}
