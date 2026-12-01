//! /swarm (ADR 0380): parsing, cap clamping, brief composition, the turn's
//! live-agent cap, and the catalog/help/ACP advertising that must not drift.

const std = @import("std");
const testing = std.testing;
const swarm = @import("swarm_cmd.zig");
const slash_turns = @import("slash_turns.zig");

fn run(line: []const u8) !swarm.Request {
    const parsed = swarm.parse(line) orelse return error.NotSwarm;
    return switch (parsed) {
        .run => |req| req,
        else => error.NotARun,
    };
}

test "parse: bare is usage, other words are not /swarm" {
    try testing.expect(swarm.parse("/swarm").? == .usage);
    try testing.expect(swarm.parse("  /swarm  \t").? == .usage);
    try testing.expect(swarm.parse("/swarmy build it") == null);
    try testing.expect(swarm.parse("please /swarm build it") == null);
    try testing.expect(swarm.parse("/swar build it") == null);
    try testing.expect(!swarm.runsTurn("/swarm"));
    try testing.expect(swarm.runsTurn("/swarm build it"));
}

test "parse: default cap, every -n spelling, and a goal that mentions flags" {
    const plain = try run("/swarm add tests for every module");
    try testing.expectEqual(swarm.default_agents, plain.agents);
    try testing.expectEqualStrings("add tests for every module", plain.goal);
    try testing.expect(plain.asked == null);
    for ([_][]const u8{ "/swarm -n 4 do it", "/swarm -n4 do it", "/swarm -n=4 do it", "/swarm --agents 4 do it", "/swarm --agents=4 do it", "/swarm\t-n  4   do it  " }) |line| {
        const req = try run(line);
        try testing.expectEqual(@as(u32, 4), req.agents);
        try testing.expectEqualStrings("do it", req.goal);
        try testing.expect(req.asked == null);
    }
    const later = try run("/swarm fix the -n flag parser");
    try testing.expectEqual(swarm.default_agents, later.agents);
    try testing.expectEqualStrings("fix the -n flag parser", later.goal);
}

test "parse: -n clamps to the batch range and remembers what was asked" {
    const cases = [_]struct { line: []const u8, agents: u32, asked: ?u64 }{
        .{ .line = "/swarm -n 20 go", .agents = swarm.max_agents, .asked = 20 },
        .{ .line = "/swarm -n 9 go", .agents = swarm.max_agents, .asked = 9 },
        .{ .line = "/swarm -n 8 go", .agents = 8, .asked = null },
        .{ .line = "/swarm -n 2 go", .agents = 2, .asked = null },
        .{ .line = "/swarm -n 1 go", .agents = swarm.min_agents, .asked = 1 },
        .{ .line = "/swarm -n 0 go", .agents = swarm.min_agents, .asked = 0 },
    };
    for (cases) |case| {
        const req = try run(case.line);
        try testing.expectEqual(case.agents, req.agents);
        try testing.expectEqual(case.asked, req.asked);
    }
    // The hard maximum is the batch width and the live subagent cap.
    try testing.expectEqual(@import("subagent_spawn.zig").max_live, swarm.max_agents);
    try testing.expect(swarm.min_agents <= swarm.default_agents and swarm.default_agents <= swarm.max_agents);
}

test "parse: malformed options are usage errors, not turns" {
    for ([_][]const u8{ "/swarm -n abc go", "/swarm -n 4", "/swarm -n", "/swarm -x go", "/swarm --agents= go", "/swarm -n -3 go" }) |line| {
        const parsed = swarm.parse(line).?;
        try testing.expect(parsed == .invalid);
        try testing.expect(!swarm.runsTurn(line));
    }
}

test "brief: goal first, the cap in every rule, one batch, unverified reports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try swarm.userText(a, .{ .agents = 4, .goal = "port the CLI to the new parser" });
    try testing.expect(std.mem.startsWith(u8, text, "port the CLI to the new parser\n\n" ++ swarm.marker));
    try testing.expect(swarm.isTurnText(text));
    for ([_][]const u8{ "at most 4 parallel subagents", "ONE subagent call with a tasks array of 2 to 4 entries", "past 4 live agents are refused", "unverified claims", "agent_output", "shared_cwd", "do the work yourself without subagents", "one line per agent" }) |needle|
        try testing.expect(std.mem.indexOf(u8, text, needle) != null);
    try testing.expect(std.mem.endsWith(u8, text, "]"));
    // The orchestrator, intent and titles read the goal alone.
    const orchestrator = @import("orchestrator_mode.zig");
    try testing.expectEqualStrings("port the CLI to the new parser", orchestrator.stripHarnessNotes(text));
    try testing.expect(!swarm.isTurnText("port the CLI to the new parser"));
}

test "notice names the cap, a clamp, and /workers only on the line REPL" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("swarm: up to 6 parallel agents; /workers shows them", try swarm.notice(a, .{ .agents = 6, .goal = "g" }, true));
    try testing.expectEqualStrings("swarm: up to 8 parallel agents (asked for 30)", try swarm.notice(a, .{ .agents = 8, .goal = "g", .asked = 30 }, false));
}

test "command prints usage with the limits for bare and malformed /swarm" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expect(!try swarm.command("/review x", &aw.writer));
    try testing.expect(try swarm.command("/swarm", &aw.writer));
    try testing.expectEqualStrings(swarm.usage, aw.writer.buffered());
    try testing.expect(std.mem.indexOf(u8, swarm.usage, "6 agents by default, 8 at most") != null);
    aw.clearRetainingCapacity();
    try testing.expect(try swarm.command("/swarm -n lots go", &aw.writer));
    try testing.expect(std.mem.startsWith(u8, aw.writer.buffered(), "/swarm: -n takes a whole number"));
    try testing.expect(std.mem.endsWith(u8, aw.writer.buffered(), swarm.usage));
}

test "the swarm cap bounds live agents and whole batches only while armed" {
    defer swarm.arm(null);
    const spawn = @import("subagent_spawn.zig");
    swarm.arm(null);
    try testing.expect(swarm.liveRefusal(7) == null);
    try testing.expect(swarm.batchRefusal(0, 8) == null);
    try testing.expect(spawn.refuse(false, "a", "build it", 5) == null);
    swarm.arm(.{ .agents = 4, .goal = "g" });
    try testing.expectEqual(@as(?u32, 4), swarm.armed());
    try testing.expect(swarm.liveRefusal(3) == null);
    try testing.expect(std.mem.indexOf(u8, swarm.liveRefusal(4).?, "at most 4 agents") != null);
    try testing.expect(swarm.batchRefusal(0, 4) == null);
    try testing.expect(swarm.batchRefusal(1, 3) == null);
    try testing.expect(std.mem.indexOf(u8, swarm.batchRefusal(0, 5).?, "more than 4 agents") != null);
    try testing.expect(swarm.batchRefusal(2, 3) != null);
    // Scalar spawns pass through the same admission gate.
    try testing.expect(spawn.refuse(false, "a", "build it", 3) == null);
    try testing.expect(std.mem.startsWith(u8, spawn.refuse(false, "a", "build it", 4).?, "swarm limit"));
    // The global cap still wins first, and children still cannot spawn.
    try testing.expect(std.mem.startsWith(u8, spawn.refuse(false, "a", "build it", spawn.max_live).?, "too many agents"));
    try testing.expect(std.mem.startsWith(u8, spawn.refuse(true, "a", "build it", 0).?, "subagents cannot"));
    swarm.arm(null);
    try testing.expect(swarm.armed() == null);
}

/// expand/fromJson preload the folded launch tools; put the session back.
const Folds = struct {
    sub: bool,
    out: bool,
    fn save() Folds {
        const fold = @import("native_fold.zig");
        return .{ .sub = fold.isLoaded("subagent"), .out = fold.isLoaded("agent_output") };
    }
    fn restore(self: Folds) void {
        const fold = @import("native_fold.zig");
        if (!self.sub) fold.unloadForTest("subagent");
        if (!self.out) fold.unloadForTest("agent_output");
    }
};

test "slash_turns: /swarm and /issue expand once per turn; anything else disarms" {
    const folds = Folds.save();
    defer folds.restore();
    defer swarm.arm(null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    const turn = (try slash_turns.expand(a, "/swarm -n 3 split the docs", &aw.writer)).?;
    try testing.expectEqual(@as(u32, 3), turn.swarm.?.agents);
    try testing.expect(std.mem.startsWith(u8, turn.text, "split the docs\n\n" ++ swarm.marker));
    try testing.expectEqualStrings("⚡ swarm: up to 3 parallel agents; /workers shows them\n", aw.writer.buffered());
    try testing.expectEqual(@as(?u32, 3), swarm.armed());
    const fold = @import("native_fold.zig");
    if (fold.enabled) try testing.expect(fold.isLoaded("subagent") and fold.isLoaded("agent_output"));
    try testing.expect(slash_turns.startsTurn("/swarm split the docs"));
    try testing.expect(!slash_turns.startsTurn("/swarm"));
    const issue = (try slash_turns.expand(a, "/issue the stream stalled", null)).?;
    try testing.expect(issue.swarm == null);
    try testing.expect(std.mem.endsWith(u8, issue.text, "Report: the stream stalled"));
    try testing.expect(swarm.armed() == null);
    swarm.arm(.{ .agents = 5, .goal = "g" });
    try testing.expect((try slash_turns.expand(a, "/swarm", null)) == null);
    try testing.expect(swarm.armed() == null);
    swarm.arm(.{ .agents = 5, .goal = "g" });
    try testing.expect((try slash_turns.expand(a, "just a prompt", null)) == null);
    try testing.expect(swarm.armed() == null);
}

test "--json swarm request runs the same brief; other requests disarm" {
    const folds = Folds.save();
    defer folds.restore();
    defer swarm.arm(null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const obj = (try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"swarm\",\"text\":\"split the docs\",\"agents\":30}", .{})).object;
    const text = try swarm.fromJson(a, "swarm", obj, "  split the docs ");
    try testing.expectEqualStrings(try swarm.userText(a, .{ .agents = 8, .goal = "split the docs" }), text);
    try testing.expectEqual(@as(?u32, 8), swarm.armed());
    const plain = (try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"swarm\",\"text\":\"g\"}", .{})).object;
    try testing.expect(std.mem.indexOf(u8, try swarm.fromJson(a, "swarm", plain, "g"), "at most 6 parallel") != null);
    try testing.expectEqualStrings("hello", try swarm.fromJson(a, "user", plain, "hello"));
    try testing.expect(swarm.armed() == null);
}

test "/swarm is one catalog entry, in /help, advertised over ACP with its usage hint" {
    const catalog = @import("command_catalog.zig");
    const item = catalog.match("/swarm -n 3 go").?;
    try testing.expectEqualStrings("/swarm", item.name);
    try testing.expectEqualStrings("/swarm [-n N] <goal>", item.usage);
    const limits = std.fmt.comptimePrint("default {d}, max {d}", .{ swarm.default_agents, swarm.max_agents });
    try testing.expect(std.mem.indexOf(u8, item.desc, limits) != null);
    var in_help: usize = 0;
    for (@import("help.zig").sections) |sec| for (sec.names) |name| {
        if (std.mem.eql(u8, name, "/swarm")) in_help += 1;
    };
    try testing.expectEqual(@as(usize, 1), in_help);
    var advertised: usize = 0;
    for (@import("acp_protocol.zig").slashCommands()) |cmd| if (std.mem.eql(u8, cmd.name, "swarm")) {
        advertised += 1;
        // ACP's hint follows the typed command, so it carries only the arguments (ADR 0382).
        try testing.expectEqualStrings("[-n N] <goal>", cmd.input.hint);
    };
    try testing.expectEqual(@as(usize, 1), advertised);
}
