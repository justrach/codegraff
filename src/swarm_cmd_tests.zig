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
    // ADR 0383: dependent waves, shared fields, scope, merge and retry rules.
    for ([_][]const u8{ "swarm the independent wave", "then_first", "context, scope and deliverable fields", "edits outside the goal", "children commit on their branches", "git merge each kept branch", "retry is likely safe", "one scalar call each", "it waits for all", "sets agent \"researcher\" or \"reviewer\"", "set its own isolation, effort or tier" }) |needle|
        try testing.expect(std.mem.indexOf(u8, text, needle) != null);
    // Paid every swarm turn: no longer than the ADR 0380 brief (1705 bytes at N=6).
    const bare = try swarm.userText(a, .{ .agents = 6, .goal = "" });
    try testing.expect(bare.len <= 1705);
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
    var buf: [320]u8 = undefined;
    try testing.expect(swarm.batchRefusal(&buf, 0, 8) == null);
    try testing.expect(spawn.refuse(false, "a", "build it", 5) == null);
    swarm.arm(.{ .agents = 4, .goal = "g" });
    try testing.expectEqual(@as(?u32, 4), swarm.armed());
    try testing.expect(swarm.liveRefusal(3) == null);
    try testing.expectEqualStrings("swarm limit: 4 agents are already running and this turn allows 4 at a time; collect their reports before spawning more", swarm.liveRefusal(4).?);
    try testing.expect(swarm.batchRefusal(&buf, 0, 4) == null);
    try testing.expect(swarm.batchRefusal(&buf, 1, 3) == null);
    try testing.expect(std.mem.indexOf(u8, swarm.batchRefusal(&buf, 0, 5).?, "a batch of 5 is over this turn's cap of 4 agents; no agents started") != null);
    try testing.expect(swarm.batchRefusal(&buf, 2, 3) != null);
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
    const turn = (try slash_turns.expand(a, "/swarm -n 3 split the docs", .{ .notices = &aw.writer })).?;
    try testing.expectEqual(@as(u32, 3), turn.swarm.?.agents);
    try testing.expect(std.mem.startsWith(u8, turn.text, "split the docs\n\n" ++ swarm.marker));
    try testing.expectEqualStrings("⚡ swarm: up to 3 parallel agents; /workers shows them\n", aw.writer.buffered());
    try testing.expectEqual(@as(?u32, 3), swarm.armed());
    const fold = @import("native_fold.zig");
    if (fold.enabled) try testing.expect(fold.isLoaded("subagent") and fold.isLoaded("agent_output"));
    try testing.expect(slash_turns.startsTurn("/swarm split the docs"));
    try testing.expect(!slash_turns.startsTurn("/swarm"));
    const issue = (try slash_turns.expand(a, "/issue the stream stalled", .{})).?;
    try testing.expect(issue.swarm == null);
    try testing.expect(std.mem.endsWith(u8, issue.text, "Report: the stream stalled"));
    try testing.expect(swarm.armed() == null);
    swarm.arm(.{ .agents = 5, .goal = "g" });
    try testing.expect((try slash_turns.expand(a, "/swarm", .{})) == null);
    try testing.expect(swarm.armed() == null);
    swarm.arm(.{ .agents = 5, .goal = "g" });
    try testing.expect((try slash_turns.expand(a, "just a prompt", .{})) == null);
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
    const turn = try swarm.fromJson(a, "swarm", obj, "  split the docs ", null);
    try testing.expectEqualStrings(try swarm.userText(a, .{ .agents = 8, .goal = "split the docs" }), turn.text);
    try testing.expectEqual(@as(?u64, 30), turn.swarm.?.asked);
    try testing.expectEqual(@as(?u32, 8), swarm.armed());
    const plain = (try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"swarm\",\"text\":\"g\"}", .{})).object;
    try testing.expect(std.mem.indexOf(u8, (try swarm.fromJson(a, "swarm", plain, "g", null)).text, "at most 6 parallel") != null);
    swarm.arm(.{ .agents = 3, .goal = "g" });
    // A side request or an @agent steer on --json keeps the cap; a new ask ends it.
    try testing.expectEqualStrings("& check the logs", (try swarm.fromJson(a, "user", plain, "& check the logs", null)).text);
    try testing.expectEqual(@as(?u32, 3), swarm.armed());
    _ = try swarm.fromJson(a, "user", plain, "@agent-1 also check b", null);
    try testing.expectEqual(@as(?u32, 3), swarm.armed());
    try testing.expectEqualStrings("hello", (try swarm.fromJson(a, "user", plain, "hello", null)).text);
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

test "ADR 0383: a parked swarm's wake, a side request and a steer keep the cap; a new ask ends it" {
    const folds = Folds.save();
    defer folds.restore();
    defer swarm.arm(null);
    const interactive = @import("subagent_interactive.zig");
    const was_notice = interactive.line_notice;
    defer interactive.line_notice = was_notice;
    interactive.line_notice = false;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = (try slash_turns.expand(a, "/swarm -n 3 split the docs", .{})).?;
    try testing.expectEqual(@as(?u32, 3), swarm.armed());
    // The idle wake both surfaces synthesise when a parked worker finishes.
    interactive.line_notice = true;
    try testing.expect(!slash_turns.userTurn("[agent 2 completed] Read its report with agent_output (no wait)."));
    try testing.expect((try slash_turns.expand(a, "[agent 2 completed] Read its report with agent_output (no wait).", .{})) == null);
    try testing.expectEqual(@as(?u32, 3), swarm.armed());
    // Wake text is not the user's: even a slash line in it never expands or re-arms.
    try testing.expect((try slash_turns.expand(a, "/swarm -n 8 peer mail", .{})) == null);
    try testing.expectEqual(@as(?u32, 3), swarm.armed());
    interactive.line_notice = false;
    for ([_][]const u8{ "& check the logs meanwhile", "@agent-2 also cover the README" }) |line| {
        try testing.expect(!slash_turns.userTurn(line));
        try testing.expect((try slash_turns.expand(a, line, .{})) == null);
        try testing.expectEqual(@as(?u32, 3), swarm.armed());
    }
    // The line REPL's queued follow-up continues the turn it was typed into.
    try testing.expect((try slash_turns.expand(a, "also handle the changelog", .{ .steer = true })) == null);
    try testing.expectEqual(@as(?u32, 3), swarm.armed());
    // An explicit /swarm is always a new swarm, steer or not.
    _ = (try slash_turns.expand(a, "/swarm -n 5 again", .{ .steer = true })).?;
    try testing.expectEqual(@as(?u32, 5), swarm.armed());
    try testing.expect(slash_turns.userTurn("thanks, now write the release notes"));
    try testing.expect((try slash_turns.expand(a, "thanks, now write the release notes", .{})) == null);
    try testing.expect(swarm.armed() == null);
}

test "ADR 0383: a batch refusal names the agents already running" {
    defer swarm.arm(null);
    var buf: [320]u8 = undefined;
    swarm.arm(.{ .agents = 4, .goal = "g" });
    try testing.expectEqualStrings("swarm limit: 2 agents are still running, so a batch of 3 would put 5 live over this turn's cap of 4; no agents started. Collect the running ones with agent_output first, or launch at most 2 now", swarm.batchRefusal(&buf, 2, 3).?);
    try testing.expect(std.mem.startsWith(u8, swarm.batchRefusal(&buf, 1, 4).?, "swarm limit: 1 agent is still running"));
    try testing.expectEqualStrings("swarm limit: 4 agents from earlier launches are still running and this turn allows 4 at a time; no agents started. Collect them with agent_output first", swarm.batchRefusal(&buf, 4, 2).?);
    try testing.expect(std.mem.indexOf(u8, swarm.batchRefusal(&buf, 0, 5).?, "Merge pieces") != null);
    swarm.arm(.{ .agents = 2, .goal = "g" });
    try testing.expect(swarm.liveRefusal(1) == null);
    try testing.expectEqualStrings("swarm limit: 3 agents are already running and this turn allows 2 at a time; collect their reports before spawning more", swarm.liveRefusal(3).?);
}

test "ADR 0383: arming a swarm leaves one trace note with requested and effective N" {
    defer swarm.arm(null);
    const folds = Folds.save();
    defer folds.restore();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var tracer: @import("trace.zig").Tracer = .{ .io = testing.io, .gpa = testing.allocator, .out = &aw.writer, .start = std.Io.Timestamp.now(testing.io, .awake) };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = (try slash_turns.expand(arena.allocator(), "/swarm -n 20 go", .{ .tracer = &tracer })).?;
    const logged = aw.writer.buffered();
    try testing.expect(std.mem.indexOf(u8, logged, "\"swarm\"") != null);
    try testing.expect(std.mem.indexOf(u8, logged, "agents=8 requested=20") != null);
}

test "one-level fan-out: a child cannot launch a batch, a scalar spawn or a swarm" {
    defer swarm.arm(null);
    swarm.arm(.{ .agents = 4, .goal = "g" });
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const obj = (try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"tasks\":[{\"description\":\"a\",\"prompt\":\"read a\"},{\"description\":\"b\",\"prompt\":\"read b\"}]}", .{})).object;
    const ctx: @import("tools.zig").ToolCtx = .{ .gpa = gpa, .io = testing.io, .client = undefined, .provider = undefined, .registry = null, .tracer = null, .approvals = null, .from_sub = true };
    const out = try @import("subagent_batch.zig").exec(ctx, obj);
    defer gpa.free(out.text);
    try testing.expect(out.is_error and std.mem.startsWith(u8, out.text, "subagents cannot spawn"));
    try testing.expect(std.mem.startsWith(u8, @import("subagent_spawn.zig").refuse(true, "a", "build it", 0).?, "subagents cannot"));
}
