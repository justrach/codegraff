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
const handback = @import("subagent_handback.zig");
pub fn spawnSubBackground(ctx: ToolCtx, label: []const u8, prompt: []const u8, sys_override: ?[]const u8, niche: []const u8, isolation: Isolation, isolation_fallback: bool, pin: ?Provider, effort: ?main_mod.ReasoningEffort, ask: vision_ask.Ask) !ToolOutput {
    const registered = try register(ctx, label, prompt, sys_override, niche, isolation, isolation_fallback, pin, effort, ask, false);
    return .{ .text = registered.receipt, .background_agent_id = registered.id };
}

pub fn spawnChecked(ctx: ToolCtx, label: []const u8, prompt: []const u8, sys_override: ?[]const u8, niche: []const u8, isolation: Isolation, isolation_fallback: bool, pin: ?Provider, effort: ?main_mod.ReasoningEffort, ask: vision_ask.Ask) !ToolOutput {
    const registered = try registerImpl(ctx, label, prompt, sys_override, niche, isolation, isolation_fallback, pin, effort, ask, false, true);
    return .{ .text = registered.receipt, .background_agent_id = registered.id };
}

pub const Registration = struct { id: u32, receipt: []u8 };

/// A joined caller waits on this same registered job. It does not park the lead.
pub fn register(ctx: ToolCtx, label: []const u8, prompt: []const u8, sys_override: ?[]const u8, niche: []const u8, isolation: Isolation, isolation_fallback: bool, pin: ?Provider, effort: ?main_mod.ReasoningEffort, ask: vision_ask.Ask, joined: bool) !Registration {
    return registerImpl(ctx, label, prompt, sys_override, niche, isolation, isolation_fallback, pin, effort, ask, joined, false);
}

fn registerImpl(ctx: ToolCtx, label: []const u8, prompt: []const u8, sys_override: ?[]const u8, niche: []const u8, isolation: Isolation, isolation_fallback: bool, pin: ?Provider, effort: ?main_mod.ReasoningEffort, ask: vision_ask.Ask, joined: bool, enforce_cap: bool) !Registration {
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
    const job = try gpa.create(AgentJob);
    job.* = .{
        .id = 0,
        .label = label_c,
        .prompt = prompt_c,
        .sys_override = sys_c,
        .niche = niche_c,
        .isolation = isolation,
        .isolation_fallback = isolation_fallback,
        .pin = owned_pin,
        .effort = effort,
        .owned = owned,
        .owner = owner,
        .ask = ask.rebased(prompt_c), // the caller's arena dies with this call
        .ctx = owned_ctx,
    };

    subagent.g_agent_jobs.mutex.lockUncancelable(ctx.io);
    if (enforce_cap) {
        var live: u32 = 0;
        for (subagent.g_agent_jobs.list.items) |other| if (!other.done) {
            live += 1;
        };
        // A dependent (after_first) launch passed the admission gate before
        // its wait; recheck the swarm turn's cap too now that it registers (ADR 0383).
        if (live >= @import("subagent_spawn.zig").max_live or @import("swarm_cmd.zig").liveRefusal(live) != null) {
            subagent.g_agent_jobs.mutex.unlock(ctx.io);
            gpa.destroy(job);
            return error.TooManyLiveAgents;
        }
    }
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
    const receipt = (if (state) |saved| std.fmt.allocPrint(
        gpa,
        "[agent {d} started: {s}] [task_id {s}]\n{s}{s}{s}{s}{s}{s}. agent_message queues feedback; subagent_resume continues the retained conversation after completion.",
        .{ job.id, job.label, saved.record.id, pin_line, pin_sep, missing, missing_sep, notice, wait },
    ) else std.fmt.allocPrint(gpa, "[agent {d} started: {s}]\n{s}{s}{s}{s}{s}{s}.", .{ job.id, job.label, pin_line, pin_sep, missing, missing_sep, notice, wait })) catch |err| {
        subagent.g_agent_jobs.mutex.unlock(ctx.io);
        gpa.destroy(job);
        return err;
    };
    if (!@import("worker_handoff.zig").committableLocked(ctx)) {
        subagent.g_agent_jobs.mutex.unlock(ctx.io);
        gpa.free(receipt);
        gpa.destroy(job);
        return error.Interrupted;
    }
    subagent.g_agent_jobs.list.append(gpa, job) catch |err| {
        subagent.g_agent_jobs.mutex.unlock(ctx.io);
        gpa.free(receipt);
        gpa.destroy(job);
        return err;
    };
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
