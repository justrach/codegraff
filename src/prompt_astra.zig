//! Behavioral guidance for the GPT-6 generation's Astra and Sol tiers (every
//! `gpt-6` / `gpt-6.N` release), selected at request time so model switches
//! cannot leave it on another model's prompt. API features belong in the wire
//! layer, not in instructions claiming tools we do not expose.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const prompts = @import("prompts.zig");

const guidance =
    \\Infer intent and scope from the conversation. Treat requests to change,
    \\build, or fix as authorization to do the in-scope work and finish it.
    \\For review, explanation, or planning, inspect and report unless changes are
    \\also requested. Resolve routine gaps with reasonable assumptions; ask only
    \\when an answer materially changes the result or a real ambiguity blocks it.
    \\Complete independent authorized work before presenting a concrete choice.
    \\Respect tool gates, task boundaries, and destructive-action restrictions;
    \\do not invent extra approval flows or hypothetical-risk checklists.
    \\
    \\Explicit user instructions outrank skill guidelines, subject to system and
    \\developer instructions. If a skill blocks work, link its exact SKILL.md,
    \\quote the relevant rule, and distinguish the rule from your interpretation.
    \\
    \\Lead with the useful result. Write concise, connected paragraphs in plain
    \\language; use lists when they clarify steps or comparisons. Avoid stock
    \\phrases, unnecessary headings, and unrequested contrasts. Keep technical
    \\detail proportional to the reader and inter-agent messages legible.
    \\
    \\Run meaningful checks proportional to the change and required project
    \\checks. Avoid tests that only mirror trivial implementation. After checks
    \\pass, repeat or broaden them only for new changes, failures, or unresolved
    \\concerns; then complete the task.
;

const delegation =
    \\
    \\Delegate only bounded, independent work that can save time or improve
    \\quality while useful local work continues. Keep the critical path local,
    \\respect available tools, depth and concurrency limits, and integrate the
    \\results. Do not create recursive delegation chains.
;

/// Guided tiers (ADR 0172). Luna, mini and any other tier stay on the base
/// prompt on purpose, so the match is by tier name, never by "gpt-6" alone.
const tiers = [_]struct { name: []const u8, label: []const u8 }{
    .{ .name = "astra", .label = "Astra" },
    .{ .name = "sol", .label = "Sol" },
};

const Match = struct { version: []const u8, label: []const u8 };

/// `[vendor/]gpt-6[.N]-<tier>[-snapshot]`: a dotted successor of a guided tier
/// matches without a code change, so a new release cannot silently miss it.
fn match(model: []const u8) ?Match {
    const bare = model[if (std.mem.lastIndexOfScalar(u8, model, '/')) |i| i + 1 else 0..];
    if (!std.mem.startsWith(u8, bare, "gpt-6")) return null;
    var end: usize = "gpt-6".len;
    if (end < bare.len and bare[end] == '.') {
        const minor = end + 1;
        end = minor;
        while (end < bare.len and std.ascii.isDigit(bare[end])) end += 1;
        if (end == minor) return null;
    }
    if (end >= bare.len or bare[end] != '-') return null;
    const rest = bare[end + 1 ..];
    for (tiers) |tier| {
        if (std.mem.startsWith(u8, rest, tier.name) and (rest.len == tier.name.len or rest[tier.name.len] == '-'))
            return .{ .version = bare["gpt-".len..end], .label = tier.label };
    }
    return null;
}

fn heading(alloc: std.mem.Allocator, model: []const u8) !?[]const u8 {
    const m = match(model) orelse return null;
    // GPT-6 Astra keeps its original heading, so its prompt (and cache prefix) is unchanged.
    if (std.mem.eql(u8, m.version, "6") and std.mem.eql(u8, m.label, "Astra")) return "# Astra working guidance";
    return try std.fmt.allocPrint(alloc, "# GPT-{s} {s} working guidance", .{ m.version, m.label });
}

pub fn append(self: *Agent, base: []const u8) ![]const u8 {
    const title = try heading(self.scratchAlloc(), self.provider.model) orelse return base;
    const fanout = !self.sub and prompts.detectCaps().subagents;
    return std.mem.concat(self.scratchAlloc(), u8, &.{ base, "\n", title, "\n", guidance, if (fanout) delegation else "" });
}

test "guidance headings follow the Astra and Sol tiers across GPT-6 versions" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    for ([_][2][]const u8{
        .{ "gpt-6-astra", "# Astra working guidance" },
        .{ "gpt-6-astra-2026-09-03", "# Astra working guidance" },
        .{ "gpt-6-sol", "# GPT-6 Sol working guidance" },
        .{ "gpt-6.1-sol", "# GPT-6.1 Sol working guidance" },
        .{ "gpt-6.2-sol", "# GPT-6.2 Sol working guidance" },
        .{ "openai/gpt-6.2-astra", "# GPT-6.2 Astra working guidance" },
        // A release that is not in the catalog yet still gets its tier's guidance.
        .{ "gpt-6.3-sol", "# GPT-6.3 Sol working guidance" },
        .{ "gpt-6.10-astra-2027-01-15", "# GPT-6.10 Astra working guidance" },
    }) |case| try std.testing.expectEqualStrings(case[1], (try heading(a, case[0])).?);
    // Luna and mini are deliberately unguided; near-miss names and other generations are not this family.
    for ([_][]const u8{ "gpt-6-luna", "gpt-6.2-luna", "gpt-6.1-mini", "gpt-6.1", "gpt-6", "gpt-6.2-solish", "gpt-6.-sol", "gpt-6x-sol", "gpt-60-sol", "gpt-7-sol", "gpt-5.6-sol", "my-gpt-6-sol" }) |model|
        try std.testing.expect(try heading(a, model) == null);
}

test "Astra guidance follows model switches, child limits and output schemas" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var agent: Agent = .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = "codex", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-6-astra", .context = 270_000 },
        .messages = std.json.Array.init(arena),
        .sub = false,
        .label = "",
        .out = null,
        .sys_normal = "BASE",
    };
    const compose = @import("agent_request_body_responses.zig").schemaAwarePrompt;
    for ([_][]const u8{ "gpt-6-astra", "openai/gpt-6-astra", "gpt-6-astra-2026-09-03" }) |model| {
        agent.provider.model = model;
        const result = try compose(&agent);
        try std.testing.expect(std.mem.startsWith(u8, result, "BASE\n"));
        try std.testing.expect(std.mem.indexOf(u8, result, "# Astra working guidance") != null);
        try std.testing.expectEqual(prompts.detectCaps().subagents, std.mem.indexOf(u8, result, "Delegate only bounded") != null);
    }
    agent.sub = true;
    agent.output_schema = "{\"type\":\"object\"}";
    const child = try compose(&agent);
    try std.testing.expect(std.mem.indexOf(u8, child, "# Astra working guidance") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "Delegate only bounded") == null);
    try std.testing.expect(std.mem.indexOf(u8, child, "A JSON output schema is enforced") != null);
    agent.output_schema = null;
    agent.sub = false;
    for ([_][]const u8{ "gpt-5.5", "gpt-6-astraish" }) |model| { // gpt-5.6 and Gemini have their own notes (prompt_guidance.zig)
        agent.provider.model = model;
        try std.testing.expectEqualStrings("BASE", try compose(&agent));
    }
}

test "GPT6 emitted requests keep one stable guidance block and refresh on model switches" {
    const testing = std.testing;
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    for ([_][]const u8{ "openai", "codex", "codegraff" }) |provider| {
        var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, provider, .responses, "gpt-6-astra");
        agent.reasoning = .medium;
        for ([_][]const u8{ "gpt-6-astra", "gpt-6-sol", "openai/gpt-6-sol", "gpt-6-sol-2026-09-22", "gpt-6.1-sol", "openai/gpt-6.1-sol", "gpt-6.2-sol", "openai/gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.2-astra-2026-11-20", "gpt-6.3-sol", "gpt-6.2-luna", "mimo-v2.6-flash", "gpt-5.6-terra", "grok-4.6", "grok-4.7", "gpt-6-solish", "gpt-6-luna", "gpt-6-astra" }) |model| {
            agent.provider.model = model;
            const before = try agent.buildBody("[]", false, true, true);
            defer testing.allocator.free(before);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, before, .{});
            const instructions = parsed.value.object.get("instructions").?.string;
            if (try heading(a, model)) |title| {
                try testing.expectEqual(@as(usize, 1), std.mem.count(u8, instructions, title));
                try testing.expectEqual(@as(usize, 1), std.mem.count(u8, instructions, "Explicit user instructions outrank skill guidelines"));
                try testing.expectEqual(prompts.detectCaps().subagents, std.mem.indexOf(u8, instructions, "Delegate only bounded") != null);
            } else {
                try testing.expect(std.mem.indexOf(u8, instructions, "Explicit user instructions outrank skill guidelines") == null);
            }
            // ADR 0226: on codex the default medium is the catalog's level (low for gpt-6.1-sol and gpt-6.2-*).
            // ADR 0235: MiMo on the gateway thinks only at high, so the default is none.
            const effort: []const u8 = if (std.mem.eql(u8, model, "mimo-v2.6-flash"))
                (if (std.mem.eql(u8, provider, "codegraff")) "none" else "low")
            else if (std.mem.eql(u8, provider, "codex") and (std.mem.eql(u8, model, "gpt-6.1-sol") or std.mem.eql(u8, model, "gpt-6.2-sol") or std.mem.eql(u8, model, "gpt-6.2-astra")))
                "low"
            else
                "medium";
            try testing.expectEqualStrings(effort, parsed.value.object.get("reasoning").?.object.get("effort").?.string);
            var followup: std.json.ObjectMap = .empty;
            try followup.put(a, "role", .{ .string = "user" });
            try followup.put(a, "content", .{ .string = "continue with the requested work" });
            try agent.messages.append(.{ .object = followup });
            const after = try agent.buildBody("[]", false, true, true);
            defer testing.allocator.free(after);
            const appended = try std.json.parseFromSlice(std.json.Value, a, after, .{});
            try testing.expectEqualStrings(instructions, appended.value.object.get("instructions").?.string);
            try testing.expectEqualStrings(parsed.value.object.get("prompt_cache_key").?.string, appended.value.object.get("prompt_cache_key").?.string);
        }
        agent.sub = true;
        agent.provider.model = "gpt-6-sol";
        const child = try agent.buildBody("[]", false, true, true);
        defer testing.allocator.free(child);
        try testing.expect(std.mem.indexOf(u8, child, "Delegate only bounded") == null);
        try testing.expect(std.mem.indexOf(u8, child, "# GPT-6 Sol working guidance") != null);
    }
}
