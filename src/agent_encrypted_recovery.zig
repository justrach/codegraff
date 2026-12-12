//! Rejected opaque state is recoverable only from exact retained input.
//! Never retry the same blob unchanged or infer its contents from a summary.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const checkpoint = @import("compaction_checkpoint.zig");
const window = @import("compaction_window.zig");

pub const max_restores = 8;

pub fn recover(self: *Agent, message: []const u8, code: ?[]const u8, restores: *u8) bool {
    if (!window.rejectedByProvider(message, code) or restores.* >= max_restores) return false;
    if (checkpoint.restore(self) catch false) {
        restores.* += 1;
        settleAfterRestore(self, "restored exact pre-compaction input; subsequent conversation retained");
        return true;
    }
    if (namesAnotherItem(self, message) or !dropUncut(self)) return false;
    restores.* += 1;
    settleAfterRestore(self, "dropped rejected opaque state that never cut history; its exact input is retained");
    return true;
}

/// An in-stream item that never cut history sits after the exact input it
/// summarizes, so that input is still here and dropping the item continues
/// from it. A cut always leaves its item first, and a canonical window keeps
/// only part of its input: both stay for the checkpoint.
fn dropUncut(self: *Agent) bool {
    const k = window.latestBlob(self.messages.items) orelse return false;
    if (k == 0 or self.compaction_window.protects(self.gpa, self.messages.items[k])) return false;
    _ = self.messages.orderedRemove(k);
    return true;
}

/// The provider names the item it could not read ("The encrypted content for
/// item rs_... could not be verified."): when that is another item, such as an
/// encrypted reasoning item, dropping the compaction item changes nothing. A
/// message that names no item, or a compaction item without an id, is taken
/// as being about the compaction item.
fn namesAnotherItem(self: *const Agent, message: []const u8) bool {
    const key = "for item ";
    const at = std.mem.indexOf(u8, message, key) orelse return false;
    const rest = message[at + key.len ..];
    const named = rest[0 .. std.mem.indexOfAny(u8, rest, " .,;\"") orelse rest.len];
    if (named.len == 0) return false;
    const k = window.latestBlob(self.messages.items) orelse return false;
    const item = self.messages.items[k];
    const id = if (item == .object) item.object.get("id") else null;
    const own = if (id) |v| (if (v == .string) v.string else null) else null;
    return if (own) |o| !std.mem.eql(u8, o, named) else false;
}

/// Opaque state may decrypt only where it was minted: on the same provider
/// account, and some providers also bind it to the model (codex re-compacts
/// when that hash changes: `compact_remote_v2_installation.rs`,
/// `CompactionReason::CompHashChanged`). A provider or model switch therefore
/// expands it from exact retained input instead of replaying it. The
/// orchestrator's own switch between seats that share compaction state
/// (orchestrator_mode.sharesCompactionState) carries it instead, and a
/// rejection there goes through `recover`.
pub fn expandForSeatChange(self: *Agent) bool {
    if (window.latestBlob(self.messages.items) == null) return false;
    if (!(checkpoint.restore(self) catch false)) return false;
    settleAfterRestore(self, "expanded opaque compaction state before a provider or model switch; subsequent conversation retained");
    // The expanded history is real again: drop the fingerprint, or re-derive it
    // if the restored input itself still ends in an opaque item.
    self.compaction_window = window.State.canonical(self.gpa, self.messages.items) catch .{};
    return true;
}

fn settleAfterRestore(self: *Agent, note: []const u8) void {
    self.closeCodexWs();
    self.last_context_tokens = 0;
    self.context_local_tokens = 0;
    self.last_usage_includes_output = false;
    self.goal_note_fp = 0;
    @import("history_gen.zig").note(self, .compaction);
    if (self.tracer) |tr| tr.note("encrypted_state_recovery", note);
}
