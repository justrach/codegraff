//! Request policy, not a promise that a remote endpoint accepts a setting.
const std = @import("std");
const Provider = @import("provider.zig").Provider;
const Agent = @import("agent.zig").Agent;
const Str = []const u8;
const eq = std.mem.eql;

pub const Format = enum { text_format, response_format, output_config, structured_tool, schema_prompt, bridge };

/// Only used on the final formatting turn. Interactions has no schema
/// writer; its instructions must include the schema, not just refer to it.
pub fn formatting(p: Provider, rejected: bool) Format {
    return switch (p.kind) {
        .responses => .text_format,
        .interactions => .schema_prompt,
        .openai => if (rejected or std.mem.startsWith(u8, p.model, "gemini")) .structured_tool else .response_format,
        .anthropic => if (eq(u8, p.id, "claude-agent")) .bridge else if (!rejected and @import("claude_wire.zig").isClaudeApi(p.id, p.model)) .output_config else .structured_tool,
    };
}

pub fn parallelOption(p: Provider, rejected: bool) bool {
    return p.kind == .responses and !rejected;
}

fn names(msg: Str, key: Str) bool {
    const at = std.mem.indexOf(u8, msg, key) orelse return false;
    const end = at + key.len;
    const delimiters = " \t\n\r\"'`:,()[]";
    return (at == 0 or std.mem.indexOfScalar(u8, delimiters, msg[at - 1]) != null) and
        (end == msg.len or std.mem.indexOfScalar(u8, delimiters, msg[end]) != null or (end + 1 == msg.len and msg[end] == '.'));
}

/// Called only before any async tool started. One changed request per
/// explicitly unsupported option; no new send for generic 4xx failures.
pub fn adaptResponses(agent: *Agent, failure: @import("agent_responses.zig").ResponsesFailure, tools: ?Str) bool {
    if (agent.provider.kind != .responses) return false;
    if (failure.http_status) |status| if (status != 400 and status != 422) return false;
    const msg = failure.message;
    if (failure.code) |code| {
        if (!eq(u8, code, "unsupported_parameter") and !eq(u8, code, "unknown_parameter") and !eq(u8, code, "invalid_request_error")) return false;
    }
    const code = failure.code orelse "";
    if (!eq(u8, code, "unsupported_parameter") and !eq(u8, code, "unknown_parameter") and
        !std.ascii.startsWithIgnoreCase(msg, "unsupported parameter") and
        !std.ascii.startsWithIgnoreCase(msg, "unknown parameter") and
        std.mem.indexOf(u8, msg, "not supported") == null) return false;
    if (names(msg, "parallel_tool_calls")) {
        if (tools == null or tools.?.len == 0 or !parallelOption(agent.provider, agent.parallel_rejected)) return false;
        agent.parallel_rejected = true;
    } else if (names(msg, "reasoning.effort") or names(msg, "reasoning")) {
        if (agent.effort_rejected) return false;
        agent.effort_rejected = true;
    } else return false;
    agent.closeCodexWs(); // new prefix: anchor on full history
    return true;
}
