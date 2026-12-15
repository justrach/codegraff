//! Background job ownership and registration.
const std = @import("std");
const tools = @import("tools.zig");
const ToolCtx = tools.ToolCtx;
const ToolOutput = tools.ToolOutput;
const Provider = @import("provider.zig").Provider;
const Isolation = @import("fleet.zig").Isolation;
const main_mod = @import("main.zig");
const vision_ask = @import("vision_ask.zig");
const subagent = @import("subagent.zig");
const AgentJob = subagent.AgentJob;
const ledger = @import("subagent_ledger.zig");
const admission = @import("subagent_admission.zig");
const writes = @import("subagent_writes.zig");
const handback = @import("subagent_handback.zig");
pub fn spawnSubBackground(ctx: ToolCtx, label: []const u8, prompt: []const u8, sys_override: ?[]const u8, niche: []const u8, isolation: Isolation, isolation_fallback: bool, pin: ?Provider, effort: ?main_mod.ReasoningEffort, ask: vision_ask.Ask) !ToolOutput {
    const registered = try register(ctx, label, prompt, sys_override, niche, isolation, isolation_fallback, pin, effort, ask, false);
    return .{ .text = registered.receipt, .background_agent_id = registered.id };
}

pub fn spawnChecked(ctx: ToolCtx, label: []const u8, prompt: []const u8, sys_override: ?[]const u8, niche: []const u8, isolation: Isolation, isolation_fallback: bool, pin: ?Provider, effort: ?main_mod.ReasoningEffort, ask: vision_ask.Ask, paths: []const []const u8, deps: ?std.json.Value) !ToolOutput {
    const registered = try registerImpl(ctx, label, prompt, sys_override, niche, isolation, isolation_fallback, pin, effort, ask, .{ .enforce_cap = true, .paths = paths, .deps = deps });
    return .{ .text = registered.receipt, .background_agent_id = registered.id };
}

pub const Registration = struct { id: u32, receipt: []u8 };

/// A joined caller waits on this same registered job. It does not park the lead.
pub fn register(ctx: ToolCtx, label: []const u8, prompt: []const u8, sys_override: ?[]const u8, niche: []const u8, isolation: Isolation, isolation_fallback: bool, pin: ?Provider, effort: ?main_mod.ReasoningEffort, ask: vision_ask.Ask, joined: bool) !Registration {
    return registerImpl(ctx, label, prompt, sys_override, niche, isolation, isolation_fallback, pin, effort, ask, .{ .joined = joined });
}

const Options = struct {
    joined: bool = false,
    enforce_cap: bool = false,
    paths: []const []const u8 = &.{},
    deps: ?std.json.Value = null,
};

/// The batch adapter replaces task labels with native handles from this call.
fn ownDependencies(a: std.mem.Allocator, field: ?std.json.Value) ![]const u32 {
    const value = field orelse return &.{};
    if (value != .array or value.array.items.len == 0 or value.array.items.len > @import("subagent_spawn.zig").max_live) return error.InvalidDependency;
    const ids = try a.alloc(u32, value.array.items.len);
    for (ids, value.array.items) |*id, item| {
        if (item != .integer or item.integer <= 0 or item.integer > std.math.maxInt(u32)) return error.InvalidDependency;
        id.* = @intCast(item.integer);
    }
    return ids;
}

fn registerImpl(ctx: ToolCtx, label: []const u8, prompt: []const u8, sys_override: ?[]const u8, niche: []const u8, isolation: Isolation, isolation_fallback: bool, pin: ?Provider, effort: ?main_mod.ReasoningEffort, ask: vision_ask.Ask, opts: Options) !Registration {
    const joined = opts.joined;
    const gpa = ctx.gpa;
    const label_c = try gpa.dupe(u8, label);
    errdefer gpa.free(label_c);
    const prompt_c = try gpa.dupe(u8, prompt);
    errdefer gpa.free(prompt_c);
    const sys_c: ?[]u8 = if (sys_override) |s| try gpa.dupe(u8, s) else null;
    errdefer if (sys_c) |s| gpa.free(s);
    const niche_c = try gpa.dupe(u8, niche);
    errdefer gpa.free(niche_c);

    const owned = try gpa.create(@import("subagent_owned.zig").Owned);
    owned.* = .init(gpa);
    errdefer {
        owned.deinit();
        gpa.destroy(owned);
    }
    const owned_ctx = try owned.context(ctx);
    const state = ctx.retained_worker;
    const owned_pin = if (pin) |p| try owned.provider(p) else null;
    const owner = if (ctx.interactive_children) try owned.arena.allocator().dupe(u8, ctx.session_name) else null;
    // ADR 0372: a fresh worktree is cut from HEAD. Counted before the
    // registry lock: it runs git.
    const fresh_tree = isolation == .worktree and (if (state) |saved| saved.record.messages.len == 0 else true);
    var missing_buf: [256]u8 = undefined;
    const missing = handback.missingLine(&missing_buf, if (fresh_tree) handback.uncommitted(gpa, ctx.io, ctx.agent_cwd orelse ".") else 0);
    var claim = writes.Claim.init(owned_ctx.agent_cwd, niche, isolation, isolation_fallback, prompt, try writes.copy(owned.arena.allocator(), opts.paths));
    // Resume restores the saved permissions, not the new message's intent.
    if (state) |saved| if (saved.record.messages.len != 0) {
        claim.writer = !saved.record.read_only and !saved.record.text_only;
    };
    const job = try gpa.create(AgentJob);
    errdefer gpa.destroy(job);
    job.* = .{
        .id = 0,
        .label = label_c,
        .prompt = prompt_c,
        .sys_override = sys_c,
        .niche = niche_c,
        .isolation = isolation,
        .isolation_fallback = isolation_fallback,
        .claim = claim,
        .prerequisites = try ownDependencies(owned.arena.allocator(), opts.deps),
        .width = admission.width(ctx),
        .pin = owned_pin,
        .effort = effort,
        .owned = owned,
        .owner = owner,
        .ask = ask.rebased(prompt_c), // the caller's arena dies with this call
        .ctx = owned_ctx,
    };

    subagent.g_agent_jobs.mutex.lockUncancelable(ctx.io);
    errdefer subagent.g_agent_jobs.mutex.unlock(ctx.io);
    // Check again under the registry lock, including queued writers: another
    // launch may have registered during preflight or the after_first wait.
    if (opts.enforce_cap) {
        const live = admission.outstandingLocked(&subagent.g_agent_jobs);
        if (live >= @import("subagent_spawn.zig").max_live or @import("swarm_cmd.zig").liveRefusal(live) != null) return error.TooManyLiveAgents;
    }
    const queue_note = if (job.prerequisites.len != 0)
        "[queued: depends_on requires all named tasks to succeed]\n"
    else if (admission.blocked(&subagent.g_agent_jobs, claim, subagent.g_agent_jobs.list.items))
        "[queued: waiting for an earlier shared write claim]\n"
    else
        "";
    job.id = subagent.g_agent_jobs.next_id;
    subagent.g_agent_jobs.next_id += 1;
    const cards = @import("cards.zig");
    const ordinal = cards.g_subagent_seq.fetchAdd(1, .monotonic);
    var id_buf: [40]u8 = undefined;
    job.feedback.setSubId(ordinal, cards.subagentId(&id_buf, ordinal, label_c, prompt_c));
    var hint_buf: [256]u8 = undefined;
    const hint = waitHint(&hint_buf, job.id, owner);
    // An ignored pin is named on the receipt too, not only on the report that
    // arrives later: the parent may plan around this worker before then. It
    // goes under the `[agent N started: …]` line, which SDKs and the resume
    // summary parse from the start of the text.
    var next_buf: [192]u8 = undefined;
    const wait = if (ctx.early_findings) std.fmt.bufPrint(&next_buf, "Wait for the first finding or final with agent_output({{\"mode\":\"next\",\"ids\":[{d}],\"wait_ms\":600000}}). Do not poll", .{job.id}) catch unreachable else hint;
    const notice = if (ctx.early_findings) "" else handback.background_notice;
    const pin_line = vision_ask.pinLine(&job.ask);
    const pin_sep = if (pin_line.len > 0) "\n" else "";
    const missing_sep = if (missing.len > 0) "\n" else "";
    const receipt = try (if (state) |saved| std.fmt.allocPrint(
        gpa,
        "[agent {d} started: {s}] [task_id {s}]\n{s}{s}{s}{s}{s}{s}{s}. agent_message queues feedback; subagent_resume continues the retained conversation after completion.",
        .{ job.id, job.label, saved.record.id, pin_line, pin_sep, missing, missing_sep, queue_note, notice, wait },
    ) else std.fmt.allocPrint(gpa, "[agent {d} started: {s}]\n{s}{s}{s}{s}{s}{s}{s}.", .{ job.id, job.label, pin_line, pin_sep, missing, missing_sep, queue_note, notice, wait }));
    errdefer gpa.free(receipt);
    if (!@import("worker_handoff.zig").committableLocked(ctx)) return error.Interrupted;
    try subagent.g_agent_jobs.list.append(gpa, job);
    const id = job.id;
    // The ledger and child association exist before another thread can cancel
    // or admit this job. Each batch member keeps the outer tool-call ID.
    ledger.remember(gpa, ctx.io, id, label);
    if (ctx.depth == 0 and !ctx.from_sub) job.feedback.acp_child = @import("acp_v2_activity.zig").announceChild(ctx.io, job.feedback.subId(), label_c, prompt_c, ctx.parent_tool_call_id, if (isolation == .shared_cwd) owned_ctx.agent_cwd else null, !joined);
    subagent.g_agent_jobs.mutex.unlock(ctx.io);
    subagent.admitNext(gpa, ctx.io);
    if (shouldPark(joined, ctx.early_findings, ctx.batch_member, ctx.explicit_background)) @import("subagent_interactive.zig").request(ctx);
    return .{ .id = id, .receipt = receipt };
}

fn shouldPark(joined: bool, early: bool, batch: bool, explicit: bool) bool {
    return !joined and !early and !batch and !explicit;
}

test "explicit detached launches do not park the lead" {
    try std.testing.expect(shouldPark(false, false, false, false));
    try std.testing.expect(!shouldPark(false, false, false, true));
    try std.testing.expect(!shouldPark(false, true, false, false));
    try std.testing.expect(!shouldPark(true, false, false, false));
    try std.testing.expect(!shouldPark(false, false, true, false));
}

/// The receipt's wait sentence, built under the registry lock before this job
/// joins the list. With other agents of this session still running it names
/// them all: one agent_output(ids) call waits for every one, where a call per
/// id cost a round trip each (ADR 0232).
fn waitHint(buf: []u8, id: u32, owner: ?[]const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var others: usize = 0;
    for (subagent.g_agent_jobs.list.items) |other| {
        if (other.done or !sameOwner(other.owner, owner)) continue;
        w.print("{s}{d}", .{ if (others == 0) "agent_output(ids [" else ", ", other.id }) catch return singleHint(buf, id);
        others += 1;
    }
    if (others == 0) return singleHint(buf, id);
    w.print(", {d}], wait_ms>0) blocks until all of them finish", .{id}) catch return singleHint(buf, id);
    return w.buffered();
}

fn singleHint(buf: []u8, id: u32) []const u8 {
    return std.fmt.bufPrint(buf, "agent_output(id {d}, wait_ms>0) blocks until it finishes", .{id}) catch "agent_output(wait_ms>0) blocks until it finishes";
}

fn sameOwner(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

test "spawn receipt names every running agent for one agent_output(ids) wait (ADR 0232)" {
    const gpa = std.testing.allocator;
    const saved = subagent.g_agent_jobs.list;
    defer subagent.g_agent_jobs.list = saved;
    subagent.g_agent_jobs.list = .empty;
    defer subagent.g_agent_jobs.list.deinit(gpa);

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("agent_output(id 1, wait_ms>0) blocks until it finishes", waitHint(&buf, 1, null));

    var running: AgentJob = undefined;
    running.id = 1;
    running.done = false;
    running.owner = null;
    var finished = running;
    finished.id = 2;
    finished.done = true;
    var elsewhere = running;
    elsewhere.id = 4;
    elsewhere.owner = "other-session";
    try subagent.g_agent_jobs.list.appendSlice(gpa, &.{ &running, &finished, &elsewhere });
    try std.testing.expectEqualStrings("agent_output(ids [1, 3], wait_ms>0) blocks until all of them finish", waitHint(&buf, 3, null));
}

test "worker batch detached claims preserve transitive order while disjoint work passes the queue" {
    var registry: subagent.AgentJobs = .{};
    defer registry.list.deinit(std.testing.allocator);
    var tasks: [4]AgentJob = undefined;
    const sets = [_][]const []const u8{ &.{"src/a"}, &.{ "src/a", "src/b" }, &.{"src/b"}, &.{"src/other"} };
    for (&tasks, sets, 0..) |*job, paths, i| {
        job.* = .{
            .id = @intCast(i + 1),
            .label = &.{},
            .prompt = &.{},
            .niche = &.{},
            .ctx = undefined,
            .isolation = .shared_cwd,
            .isolation_fallback = false,
            .width = 2,
            .claim = writes.Claim.init(null, "", .shared_cwd, false, "Edit", paths),
        };
        try registry.list.append(std.testing.allocator, job);
    }
    try std.testing.expectEqual(&tasks[0], subagent.admitOneLocked(&registry).?);
    try std.testing.expectEqual(&tasks[3], subagent.admitOneLocked(&registry).?);
    try std.testing.expectEqual(4, admission.outstandingLocked(&registry));
    try std.testing.expect(subagent.admitOneLocked(&registry) == null);
    tasks[0].done = true;
    registry.active -= 1;
    try std.testing.expectEqual(&tasks[1], subagent.admitOneLocked(&registry).?);
    tasks[3].done = true;
    registry.active -= 1;
    try std.testing.expect(subagent.admitOneLocked(&registry) == null);
    tasks[1].done = true;
    registry.active -= 1;
    try std.testing.expectEqual(&tasks[2], subagent.admitOneLocked(&registry).?);
}

test "worker batch detached dependencies require every final and fail closed on a failed prerequisite" {
    var registry: subagent.AgentJobs = .{};
    defer registry.list.deinit(std.testing.allocator);
    var tasks: [4]AgentJob = undefined;
    for (&tasks, 1..) |*job, id| {
        job.* = .{ .id = @intCast(id), .label = &.{}, .prompt = &.{}, .niche = &.{}, .ctx = undefined, .isolation = .shared_cwd, .isolation_fallback = false };
        try registry.list.append(std.testing.allocator, job);
    }
    tasks[2].prerequisites = &.{ 1, 2 };
    tasks[3].prerequisites = &.{1};
    try std.testing.expectEqual(&tasks[0], subagent.admitOneLocked(&registry).?);
    try std.testing.expectEqual(&tasks[1], subagent.admitOneLocked(&registry).?);
    try std.testing.expect(subagent.admitOneLocked(&registry) == null);
    tasks[0].done = true;
    registry.active -= 1;
    try std.testing.expectEqual(&tasks[3], subagent.admitOneLocked(&registry).?);
    try std.testing.expect(!tasks[3].dependency_failed);
    try std.testing.expect(subagent.admitOneLocked(&registry) == null);
    tasks[1].done = true;
    tasks[1].is_error = true;
    registry.active -= 1;
    try std.testing.expectEqual(&tasks[2], subagent.admitOneLocked(&registry).?);
    try std.testing.expect(tasks[2].dependency_failed);
}

test "worker batch real detached registration waits for a foreground writer and owns paths across release" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const saved = subagent.g_agent_jobs;
    subagent.g_agent_jobs = .{ .next_id = 8971 };
    defer subagent.g_agent_jobs = saved;
    defer ledger.reset(gpa);
    defer subagent.agentJobsReap(gpa, io);
    // A depth failure is deterministic, terminal and never touches a network.
    var budget: @import("run_budget.zig").RunBudget = .{ .max_depth = 0 };
    const ctx: ToolCtx = .{
        .gpa = gpa,
        .io = io,
        .client = undefined,
        .registry = null,
        .from_sub = false,
        .approvals = null,
        .tracer = null,
        .run_budget = &budget,
        .provider = .{ .id = "fixture", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "fixture", .context = 1000 },
    };
    {
        const slot = try admission.acquire(ctx, writes.Claim.init(null, "", .shared_cwd, false, "Update", &.{"src"}));
        defer admission.release(ctx, slot);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa,
            \\{"description":"later","prompt":"Edit A","isolation":"shared_cwd","run_in_background":true,"write_set":["./src//a"]}
        , .{ .allocate = .alloc_always });
        const spawned = subagent.execSubagent(ctx, parsed.value);
        parsed.deinit();
        const receipt = try spawned;
        defer gpa.free(receipt.text);
        try std.testing.expect(!receipt.is_error and std.mem.indexOf(u8, receipt.text, "queued:") != null);
        const job = subagent.g_agent_jobs.find(8971).?;
        try std.testing.expect(!job.admitted and !job.done);
        try std.testing.expectEqualStrings("src/a", job.claim.paths[0]);
        try std.testing.expect(std.mem.indexOf(u8, job.prompt, "Declared write set") != null);
        const status = try subagent.agentOutput(gpa, io, 8971, 0);
        defer gpa.free(status.text);
        try std.testing.expect(std.mem.indexOf(u8, status.text, "queued") != null);

        // The native adapter binds an earlier handle. Even a disjoint writer
        // cannot start while its prerequisite is queued or after it fails.
        var member = ctx;
        member.batch_member = true;
        const dependent = try std.json.parseFromSlice(std.json.Value, gpa,
            \\{"description":"dependent","prompt":"Edit B","isolation":"shared_cwd","run_in_background":true,"write_set":["other"],"depends_on":[8971]}
        , .{});
        defer dependent.deinit();
        const later = try subagent.execSubagent(member, dependent.value);
        defer gpa.free(later.text);
        try std.testing.expectEqual(@as(?u32, 8972), later.background_agent_id);
        try std.testing.expect(!subagent.g_agent_jobs.find(8972).?.admitted);
    }
    try std.testing.expect(subagent.g_agent_jobs.find(8971).?.admitted);
    const finished = try subagent.agentOutput(gpa, io, 8971, 1);
    defer gpa.free(finished.text);
    try std.testing.expect(finished.is_error and std.mem.indexOf(u8, finished.text, "depth limit") != null);
    const skipped = try subagent.agentOutput(gpa, io, 8972, 1);
    defer gpa.free(skipped.text);
    try std.testing.expect(skipped.is_error and std.mem.indexOf(u8, skipped.text, "required sibling") != null);
    try std.testing.expectEqual(0, admission.outstanding(io));
}
