//! Whether a spawned child is read-only (ADR 0372). The child's tool gate
//! (agent_tool_gate.readOnlyChildAllows) enforces the answer; this decides it.

const std = @import("std");
const fleet = @import("fleet.zig");

/// A read-only persona (reviewer, researcher, skeptic, or a file with
/// `read_only: true`) is read-only on every spawn: its niche decides, so a
/// system_prompt variant, model, tier, effort or isolation override on the
/// same call cannot lift it. Otherwise an informational brief is read-only
/// unless the child was seated in a worktree to produce changes (#1813).
pub fn decide(niche: []const u8, isolation: fleet.Isolation, prompt: []const u8) bool {
    if (fleet.personaReadOnly(niche)) return true;
    return isolation != .worktree and @import("task_intent.zig").classify(prompt) == .informational;
}

fn spawnObj(a: std.mem.Allocator, raw: []const u8) !std.json.ObjectMap {
    return (try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})).object;
}

test "builtin reviewer, researcher and skeptic are read-only; implementer is not (ADR 0372)" {
    for ([_][]const u8{ "reviewer", "researcher", "skeptic" }) |name| {
        try std.testing.expect(fleet.personaReadOnly(name));
        try std.testing.expect(decide(name, .shared_cwd, "Fix the parser and commit it"));
        try std.testing.expect(decide(name, .worktree, "Fix the parser and commit it"));
    }
    try std.testing.expect(!fleet.personaReadOnly("implementer"));
    try std.testing.expect(!fleet.personaReadOnly(""));
    try std.testing.expect(!decide("implementer", .shared_cwd, "Fix the parser"));
    try std.testing.expect(!decide("", .worktree, "Explain the parser"));
    try std.testing.expect(decide("", .shared_cwd, "Explain the parser"));
}

test "a persona's read-only limit survives model, effort, tier, isolation and prompt overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const obj = try spawnObj(a,
        \\{"agent":"reviewer","model":"some-model","tier":"small","effort":"max","isolation":"worktree","system_prompt":"You fix things."}
    );
    const niche = fleet.resolveNiche(obj);
    try std.testing.expectEqualStrings("reviewer", niche);
    try std.testing.expectEqual(fleet.Isolation.worktree, fleet.resolveIsolation(obj));
    try std.testing.expect(decide(niche, fleet.resolveIsolation(obj), "Apply the fix in src/a.zig"));
}

test "read_only frontmatter loads, and promotion carries it forward" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const agent_file = @import("agent_file.zig");
    const d = agent_file.parseMarkdown("---\nname: auditor\nread_only: true\n---\nAudit it.", "auditor").?;
    try std.testing.expect(d.read_only);
    try std.testing.expect(!agent_file.parseMarkdown("---\nname: x\n---\nDo it.", "x").?.read_only);
    const toml = agent_file.parseToml(arena.allocator(), "name = \"auditor\"\nread_only = true\ndeveloper_instructions = \"Audit it.\"\n", "auditor").?;
    try std.testing.expect(toml.read_only);
    const diags = try agent_file.validateMarkdown(arena.allocator(), "---\nread_only: maybe\n---\nAudit it.");
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqualStrings("read_only", diags[0].field);
    const policy = @import("subagent_pin.zig").personaPolicyFrontmatter(arena.allocator(), "reviewer");
    try std.testing.expect(std.mem.indexOf(u8, policy, "read_only: true\n") != null);
}
