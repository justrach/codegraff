//! `/swarm [-n N] <goal>` (ADR 0380): one root turn that fans a goal out to a
//! bounded batch of parallel subagents, then checks and integrates their
//! reports. Mechanically it is a per-turn brief on the existing subagent
//! `tasks` batch plus a live-agent cap for that turn; the spawn path, its
//! approvals, budgets and handback framing are the ordinary ones.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const spawn = @import("subagent_spawn.zig");

/// A batch needs two tasks; the batch width and the live cap are one number.
pub const min_agents: u32 = 2;
pub const default_agents: u32 = 6;
pub const max_agents: u32 = spawn.max_live;

pub const usage = std.fmt.comptimePrint(
    "usage: /swarm [-n N] <goal> — split the goal into independent pieces, run them as parallel subagents, then check and integrate their reports.\n" ++
        "limits: {d} agents by default, {d} at most (-n {d}..{d}); approvals, budgets and --max-model-calls apply to every agent. /workers shows them while they run.\n",
    .{ default_agents, max_agents, min_agents, max_agents },
);

pub const Request = struct {
    agents: u32,
    goal: []const u8,
    /// The -n value when it was outside min_agents..max_agents and clamped.
    asked: ?u64 = null,
};

pub const Parsed = union(enum) {
    usage,
    invalid: []const u8,
    run: Request,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// Null when `line` is not `/swarm`. A bare `/swarm` asks for usage.
pub fn parse(line: []const u8) ?Parsed {
    const t = trim(line);
    if (!std.mem.startsWith(u8, t, "/swarm")) return null;
    if (t.len > "/swarm".len and !isSpace(t["/swarm".len])) return null; // "/swarmy"
    var rest = trim(t["/swarm".len..]);
    if (rest.len == 0) return .usage;
    var agents = default_agents;
    var asked: ?u64 = null;
    if (rest[0] == '-') {
        const word_end = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
        const word = rest[0..word_end];
        var value: []const u8 = undefined;
        var after: []const u8 = rest[word_end..];
        if (std.mem.eql(u8, word, "-n") or std.mem.eql(u8, word, "--agents")) {
            const tail = trim(after);
            const value_end = std.mem.indexOfAny(u8, tail, " \t\r\n") orelse tail.len;
            value = tail[0..value_end];
            after = tail[value_end..];
        } else if (std.mem.startsWith(u8, word, "--agents=")) {
            value = word["--agents=".len..];
        } else if (std.mem.startsWith(u8, word, "-n=")) {
            value = word["-n=".len..];
        } else if (std.mem.startsWith(u8, word, "-n")) {
            value = word["-n".len..];
        } else return .{ .invalid = "/swarm: unknown option (only -n N)" };
        const n = std.fmt.parseInt(u64, value, 10) catch return .{ .invalid = "/swarm: -n takes a whole number of agents" };
        agents = @intCast(std.math.clamp(n, min_agents, max_agents));
        if (n != agents) asked = n;
        rest = trim(after);
        if (rest.len == 0) return .{ .invalid = "/swarm: name the goal after -n N" };
    }
    return .{ .run = .{ .agents = agents, .goal = rest, .asked = asked } };
}

/// The line starts a swarm turn (as opposed to printing usage or an error).
pub fn runsTurn(line: []const u8) bool {
    const parsed = parse(line) orelse return false;
    return parsed == .run;
}

/// Every swarm brief carries this; the orchestrator keeps such a turn on the
/// root seat, because the root is the one that fans out and integrates.
pub const marker = "[harness note: swarm turn";

pub fn isTurnText(text: []const u8) bool {
    return std.mem.indexOf(u8, text, marker) != null;
}

/// The turn's user text: the goal first (titles and intent read it), then
/// the swarm brief as a harness note.
pub fn userText(arena: Allocator, req: Request) ![]const u8 {
    return std.fmt.allocPrint(arena, "{[goal]s}\n\n" ++ marker ++
        \\ — run this goal as a swarm of at most {[n]d} parallel subagents.
        \\1. Split first. Inspect only enough to cut the goal into independent pieces that can run at the same time. If it does not split into at least 2 such pieces (too small, or each step needs the previous one), say so in one line and do the work yourself without subagents.
        \\2. Launch every piece in ONE subagent call with a tasks array of 2 to {[n]d} entries. Do not spawn them one call at a time. Spawns past {[n]d} live agents are refused this turn.
        \\3. Make each task prompt stand alone: the goal it serves, the files or area it owns, what it must not touch, and what done means: the check it runs and what its report states (files changed, checks run and their results, anything skipped).
        \\4. Writers never share a file. For disjoint files set isolation "shared_cwd" and tell each writer to edit only its own files and not to commit. If pieces could overlap, keep the default worktree isolation (cut from the last commit, without uncommitted changes) and merge each kept branch yourself. A piece that only reads says so in its prompt; when every piece only reads, set agent "researcher" or "reviewer".
        \\5. Collect every report with the one agent_output call the launch receipt names, or from the wake if the session parks you. Do not poll and do not redo their work meanwhile.
        \\6. Reports are the workers' unverified claims. Check the results yourself (read the diff, run the tests or each piece's check), fix or redo what is wrong or missing, and integrate everything into one consistent result.
        \\7. End with one line per agent (what it did and whether it held up when checked), what failed or was redone, and the checks you ran.]
    , .{ .goal = req.goal, .n = req.agents });
}

/// One line for the person who typed it: the cap in force and where to watch.
pub fn notice(arena: Allocator, req: Request, repl: bool) ![]const u8 {
    const where: []const u8 = if (repl) "; /workers shows them" else "";
    if (req.asked) |n| return std.fmt.allocPrint(arena, "swarm: up to {d} parallel agents (asked for {d}){s}", .{ req.agents, n, where });
    return std.fmt.allocPrint(arena, "swarm: up to {d} parallel agents{s}", .{ req.agents, where });
}

/// REPL/ACP command path: bare `/swarm`, or a malformed one, prints usage.
/// A well-formed `/swarm <goal>` never reaches here (it is a turn).
pub fn command(line: []const u8, out: *Io.Writer) !bool {
    const parsed = parse(line) orelse return false;
    switch (parsed) {
        .invalid => |why| try out.print("{s}\n", .{why}),
        .usage, .run => {},
    }
    try out.writeAll(usage);
    try out.flush();
    return true;
}

// ── The live cap for the current swarm turn ─────────────────────────────
// Armed when a turn's input is read (every turn re-arms it, so it never
// outlives its swarm) and read by the spawn admission gates.

var g_cap = std.atomic.Value(u32).init(0);

pub fn arm(req: ?Request) void {
    g_cap.store(if (req) |r| r.agents else 0, .release);
}

pub fn armed() ?u32 {
    const cap = g_cap.load(.acquire);
    return if (cap == 0) null else cap;
}

const live_refusals = blk: {
    var arr: [max_agents + 1][]const u8 = undefined;
    for (&arr, 0..) |*slot, n| slot.* = std.fmt.comptimePrint("swarm limit: at most {d} agents at a time this turn, counting ones still running; collect their reports before spawning more", .{n});
    break :blk arr;
};

const batch_refusals = blk: {
    var arr: [max_agents + 1][]const u8 = undefined;
    for (&arr, 0..) |*slot, n| slot.* = std.fmt.comptimePrint("swarm limit: this batch would put more than {d} agents live at once, counting ones still running; no agents started. Merge pieces so the batch fits", .{n});
    break :blk arr;
};

/// One more live agent would pass the swarm cap.
pub fn liveRefusal(live: u32) ?[]const u8 {
    const cap = armed() orelse return null;
    return if (live >= cap) live_refusals[cap] else null;
}

/// A batch of `n` on top of `live` would pass the swarm cap: refuse it whole
/// rather than start some members and drop the rest.
pub fn batchRefusal(live: u32, n: usize) ?[]const u8 {
    const cap = armed() orelse return null;
    return if (@as(u64, live) + n > cap) batch_refusals[cap] else null;
}

/// `{"type":"swarm","text":"<goal>","agents":N}` on --json: the same turn as
/// the slash command. Any other request type disarms the cap and keeps its text.
pub fn fromJson(arena: Allocator, rtype: []const u8, obj: std.json.ObjectMap, text: []const u8) ![]const u8 {
    if (!std.mem.eql(u8, rtype, "swarm")) {
        arm(null);
        return text;
    }
    var req: Request = .{ .agents = default_agents, .goal = trim(text) };
    if (obj.get("agents")) |v| if (v == .integer) {
        const n: u64 = @intCast(@max(v.integer, 0));
        req.agents = @intCast(std.math.clamp(n, min_agents, max_agents));
        if (n != req.agents) req.asked = n;
    };
    arm(req);
    preload();
    return userText(arena, req);
}

/// The launch and collect tools are on the folded list; a swarm turn uses
/// both, so their full schemas ride this turn instead of costing a load.
pub fn preload() void {
    const fold = @import("native_fold.zig");
    if (!fold.enabled) return;
    fold.markIfFolded("subagent");
    fold.markIfFolded("agent_output");
}

test {
    _ = @import("swarm_cmd_tests.zig");
}
