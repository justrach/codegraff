//! Wire, effort, and history policy for Qwen4 seats on the Codegraff gateway.
//!
//! Live probes and multi-turn trajectories establish three wire properties on
//! `codegraff` Qwen4 routes (ADR 0404):
//! 1. Both `qwen4-coding` and `qwen4-35b-a3b` natively accept
//!    `reasoning_effort: "none"` (0 reasoning tokens), whereas `thinking.type`
//!    and `budget_tokens` are ignored.
//! 2. `qwen4-coding` has no upstream KV prefix cache on the gateway today and
//!    re-prefills replayed `reasoning_content` across user-turn boundaries,
//!    while `max`/`ultra` triggers multi-minute reasoning spikes. Default
//!    `medium` wires `low`, `high`/`xhigh`/`max`/`ultra` cap at `high`, and
//!    prior-turn reasoning is dropped once a new non-notice `user` turn starts
//!    (in-turn tool-call reasoning stays intact).
//! 3. `qwen4-35b-a3b` hits 96-98% KV prefix cache on the gateway, so its
//!    history keeps prior-turn reasoning untouched to preserve the prefix, and
//!    it serves as the fast worker/executor rung under `qwen4-coding`.

const std = @import("std");
const Value = std.json.Value;

const pricing = @import("pricing.zig");
const serde = @import("serde.zig");
const session_wake = @import("session_wake.zig");

/// Strip an optional `vendor/` prefix (`qwen/qwen4-35b-a3b` → `qwen4-35b-a3b`).
pub fn modelName(model: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, model, '/')) |slash| model[slash + 1 ..] else model;
}

pub fn isQwenFamily(model: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(modelName(model), "qwen");
}

pub fn isQwen4Family(model: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(modelName(model), "qwen4");
}

pub fn codegraffQwenRoute(provider_id: []const u8, model: []const u8) bool {
    return std.mem.eql(u8, provider_id, "codegraff") and isQwenFamily(model);
}

pub fn codegraffQwen4Route(provider_id: []const u8, model: []const u8) bool {
    return std.mem.eql(u8, provider_id, "codegraff") and isQwen4Family(model);
}

pub fn qwenCodingRoute(provider_id: []const u8, model: []const u8) bool {
    return std.mem.eql(u8, provider_id, "codegraff") and
        pricing.modelAliasEquals(modelName(model), "qwen4-coding");
}

/// Cached gateway Qwen seats (`qwen4-35b-a3b`) call tools announced in a user
/// message and preserve their KV prefix cache across `load_tool_schemas`.
/// `qwen4-coding` enforces the declared wire `tools` list server-side and has
/// no prefix cache today, so loaded tools must append directly to `tools`.
pub fn usesAdditionalTools(provider_id: []const u8, model: []const u8) bool {
    return codegraffQwenRoute(provider_id, model) and !qwenCodingRoute(provider_id, model);
}

pub const effort_levels: []const []const u8 = &.{ "none", "low", "medium", "high" };

/// Normalize a requested effort tag onto Qwen4's Codegraff picker levels.
pub fn normalizeEffort(requested: []const u8) []const u8 {
    if (std.mem.eql(u8, requested, "none") or std.mem.eql(u8, requested, "off")) return "none";
    if (std.mem.eql(u8, requested, "minimal") or std.mem.eql(u8, requested, "low")) return "low";
    if (std.mem.eql(u8, requested, "medium")) return "medium";
    if (std.mem.eql(u8, requested, "high") or std.mem.eql(u8, requested, "xhigh") or
        std.mem.eql(u8, requested, "max") or std.mem.eql(u8, requested, "ultra")) return "high";
    return requested;
}

/// Wire `reasoning_effort` for Codegraff Qwen4 seats.
/// `qwen4-coding` maps default `medium` → `low` (matching ADR 0237's posture)
/// and caps `xhigh`/`max`/`ultra` at `high`. `qwen4-35b-a3b` keeps `medium`
/// as `medium` and caps `xhigh`/`max`/`ultra` at `high`. Both accept `none`.
pub fn wireEffort(model: []const u8, requested: []const u8) []const u8 {
    if (std.mem.eql(u8, requested, "none") or std.mem.eql(u8, requested, "off")) return "none";
    if (std.mem.eql(u8, requested, "minimal")) return "minimal";
    if (std.mem.eql(u8, requested, "low")) return "low";
    if (std.mem.eql(u8, requested, "medium")) {
        return if (pricing.modelAliasEquals(modelName(model), "qwen4-coding")) "low" else "medium";
    }
    if (std.mem.eql(u8, requested, "high") or std.mem.eql(u8, requested, "xhigh") or
        std.mem.eql(u8, requested, "max") or std.mem.eql(u8, requested, "ultra")) return "high";
    return "low";
}

/// Uncached `qwen4-coding` drops completed prior turns' reasoning on the wire
/// while preserving in-turn tool-loop reasoning. Cached `qwen4-35b-a3b` keeps
/// the prefix intact.
pub fn stripsPriorTurnReasoning(provider_id: []const u8, model: []const u8) bool {
    return qwenCodingRoute(provider_id, model);
}

/// Index of the latest real (non-notice) `user` message, or 0 if none.
/// Background job wakes, hot-context injections, and `additional_tools`
/// announcements carry `_graff_origin` (`session_wake.isNotice`) and stay
/// inside the active turn so mid-turn reasoning is preserved across them.
pub fn lastUserTurnIndex(messages: []const Value) usize {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const m = messages[i];
        if (m != .object) continue;
        const role = m.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, "user")) continue;
        if (session_wake.isNotice(m)) continue;
        return i;
    }
    return 0;
}

/// Serialize OpenAI-chat history messages with Qwen4 prior-turn reasoning
/// trimming where active, delegating active-turn messages to
/// `serde.writeOpenAIMessageNormalized`.
pub fn writeOpenAIMessages(s: *std.json.Stringify, provider_id: []const u8, model: []const u8, messages: []const Value) !void {
    const cut = if (stripsPriorTurnReasoning(provider_id, model)) lastUserTurnIndex(messages) else 0;
    for (messages, 0..) |m, idx| {
        if (idx < cut and isAssistantWithReasoning(m)) {
            try writeAssistantWithoutReasoning(s, m);
        } else {
            try serde.writeOpenAIMessageNormalized(s, m);
        }
    }
}

fn isAssistantWithReasoning(m: Value) bool {
    if (m != .object) return false;
    const role = m.object.get("role") orelse return false;
    if (role != .string or !std.mem.eql(u8, role.string, "assistant")) return false;
    return m.object.get("reasoning_content") != null or m.object.get("reasoning") != null;
}

fn writeAssistantWithoutReasoning(s: *std.json.Stringify, m: Value) !void {
    const is_tool_call = m.object.get("tool_calls") != null;
    const null_content = if (m.object.get("content")) |v| v == .null else false;
    try s.beginObject();
    var it = m.object.iterator();
    var wrote_content = false;
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (std.mem.eql(u8, key, session_wake.origin_key)) continue;
        if (std.mem.eql(u8, key, "reasoning_content") or std.mem.eql(u8, key, "reasoning")) continue;
        try s.objectField(key);
        if (is_tool_call and null_content and std.mem.eql(u8, key, "content")) {
            try s.write("");
            wrote_content = true;
        } else {
            try s.write(kv.value_ptr.*);
        }
    }
    if (is_tool_call and null_content and !wrote_content) {
        try s.objectField("content");
        try s.write("");
    }
    try s.endObject();
}

test {
    _ = @import("qwen_wire_tests.zig");
}
