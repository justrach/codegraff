//! A single lead call can launch ordinary background jobs. The
//! batch is an envelope, not a workflow or a second worker implementation.
const std = @import("std");
const tools = @import("tools.zig");
const spawn = @import("subagent_spawn.zig");
const Value = std.json.Value;
const A = std.mem.Allocator;
const recipe_mod = @import("subagent_recipe.zig");
const width = spawn.max_live;
const Shape = error{ InvalidBatch, UnsafeTask, PlanMode };

fn populated(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const text = tools.json_args.str(obj, key) orelse return null;
    return if (std.mem.trim(u8, text, " \t\r\n").len > 0) text else null;
}

/// The root's per-turn tool ceiling charges a launch per member, as on the
/// scalar path. Malformed or over-wide arrays count as one rejected call.
pub fn cost(call: tools.ToolCall) u64 {
    if (!std.mem.eql(u8, call.name, "subagent") or call.input != .object) return 1;
    if (call.input.object.contains("after_first")) return 2; // collection plus launch
    const items = tools.json_args.arrayOf(call.input.object, "tasks") orelse return 1;
    if (items.len < 2 or items.len > width) return 1;
    return @as(u64, @intCast(items.len)) + @as(u64, if (recipe_mod.present(call.input.object)) 2 else 0);
}

/// A task may name its own persona, isolation, effort and rung (ADR 0383),
/// so read-only and writing pieces share one batch. Each must be a string;
/// the scalar path resolves (or ignores, with a trace note) the value.
const member_options = [_][]const u8{ "agent", "isolation", "effort", "tier" };

/// Normalize and preflight all briefs before registering even the first job.
/// The brief, explicit read list, permission to send a finding, and the
/// member options vary by child. Model, fork and retention remain shared, as
/// on a scalar launch.
fn prepare(a: A, obj: std.json.ObjectMap, plan_mode: bool) (A.Error || Shape)![]Value {
    // Models routinely fill the scalar envelope's description/prompt beside
    // `tasks`. They carry no per-member meaning here: ignore them rather than
    // rejecting an otherwise valid batch (observed on swarm turns).
    for ([_][]const u8{ "read_files", "after_first", "write_set", "depends_on" }) |key| if (obj.contains(key)) return error.InvalidBatch;
    if (obj.get("run_in_background")) |v| if (v != .bool or !v.bool) return error.InvalidBatch;
    const items = tools.json_args.arrayOf(obj, "tasks") orelse return error.InvalidBatch;
    if (items.len < 2 or items.len > width) return error.InvalidBatch;
    const inputs = try a.alloc(Value, items.len);
    for (inputs, items) |*input, item| {
        if (item != .object) return error.InvalidBatch;
        const early = item.object.get("early_findings");
        const reads = item.object.get("read_files");
        var own: usize = @intFromBool(item.object.contains("write_set"));
        own += @intFromBool(item.object.contains("depends_on"));
        for (member_options) |key| if (item.object.get(key)) |value| {
            if (value != .string) return error.InvalidBatch;
            own += 1;
        };
        if (item.object.count() != 2 + own + @as(usize, @intFromBool(early != null)) + @as(usize, @intFromBool(reads != null))) return error.InvalidBatch;
        if (early) |value| if (value != .bool and value != .null) return error.InvalidBatch;
        if (reads) |value| if (!@import("worker_resume_reads.zig").validList(value)) return error.InvalidBatch;
        const label = populated(item.object, "description") orelse return error.InvalidBatch;
        _ = populated(item.object, "prompt") orelse return error.InvalidBatch;
        input.* = .{ .object = .empty };
        var it = obj.iterator();
        while (it.next()) |field| {
            if (!std.mem.eql(u8, "tasks", field.key_ptr.*) and !std.mem.eql(u8, "then_first", field.key_ptr.*)) try input.object.put(a, field.key_ptr.*, field.value_ptr.*);
        }
        if (early) |value| if (value == .bool) try input.object.put(a, "early_findings", value);
        if (reads) |value| try input.object.put(a, "read_files", value);
        for ([_][]const u8{ "write_set", "depends_on" }) |key| if (item.object.get(key)) |value| try input.object.put(a, key, value);
        for (member_options) |key| if (item.object.get(key)) |value| try input.object.put(a, key, value);
        if (plan_mode and @import("fleet.zig").resolveIsolation(input.object) != .shared_cwd) return error.PlanMode;
        try input.object.put(a, "description", item.object.get("description").?);
        try input.object.put(a, "prompt", item.object.get("prompt").?);
        try input.object.put(a, "run_in_background", .{ .bool = true });
        const brief = @import("subagent_brief.zig").fromInput(a, input.object);
        if (spawn.isCleanupTask(label, brief.text)) return error.UnsafeTask;
        if (plan_mode and @import("task_intent.zig").classify(brief.text) != .informational) return error.PlanMode;
    }
    return inputs;
}

fn refusal(a: A, text: []const u8) !tools.ToolOutput {
    return .{ .text = try a.dupe(u8, text), .is_error = true, .not_started = true };
}

/// Both kinds of member re-enter the normal host, hard-policy and hook gates.
fn dispatch(ctx: tools.ToolCtx, input: Value) tools.ToolOutput {
    const call: tools.ToolCall = .{ .id = ctx.parent_tool_call_id, .name = "subagent", .input = input };
    if (ctx.host_gate) |g| if (g.check(g.context, call)) |denied| return denied;
    const result = @import("exec.zig").execReservedTool(ctx, call);
    // The envelope, not the outer tool executor, collects this member's receipt.
    @import("operation_journal.zig").delivered(ctx.io, result.journal_op);
    return result;
}

fn writeLaunch(w: *std.Io.Writer, text: []const u8) !void {
    const end = std.mem.indexOf(u8, text, "\n" ++ @import("subagent_handback.zig").background_lead) orelse
        std.mem.indexOf(u8, text, "\nWait for the first finding or final with agent_output(") orelse text.len;
    try w.print("{s}\n", .{text[0..end]});
}

pub fn exec(ctx: tools.ToolCtx, obj: std.json.ObjectMap) !tools.ToolOutput {
    if (ctx.from_sub) return refusal(ctx.gpa, "subagents cannot spawn subagents");
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const inputs = prepare(arena.allocator(), obj, @import("main.zig").plan_mode) catch |err| switch (err) {
        error.InvalidBatch => return refusal(ctx.gpa, "subagent batch: use tasks (2–8 objects with nonempty description and prompt) instead of a top-level brief. A task may also set early_findings, read_files, write_set, depends_on, and agent, isolation, effort or tier as strings; other options are shared. Batches run in the background."),
        error.UnsafeTask => return refusal(ctx.gpa, "subagent batch: a cleanup task was refused; no agents started"),
        error.PlanMode => return refusal(ctx.gpa, "subagent batch: plan mode allows only read-only briefs with shared_cwd; no agents started"),
        error.OutOfMemory => return err,
    };
    var swarm_buf: [320]u8 = undefined;
    const live = @import("subagent_admission.zig").outstanding(ctx.io);
    if (@import("swarm_cmd.zig").batchRefusal(&swarm_buf, live, inputs.len)) |why| return refusal(ctx.gpa, why);
    if (inputs.len > width -| live) return refusal(ctx.gpa, "subagent batch: too many agents running or queued; collect them before launching this group; no agents started");
    const recipe = recipe_mod.Recipe.parse(arena.allocator(), obj, inputs, @import("main.zig").plan_mode) catch |err| switch (err) {
        error.InvalidRecipe => return refusal(ctx.gpa, "subagent then_first: use {field,description,prompt,wait_ms?} with final-only source tasks, without fork_from; no workers started"),
        error.PlanMode => return refusal(ctx.gpa, "subagent then_first: unavailable in plan mode; no workers started"),
        error.UnsafeTask => return refusal(ctx.gpa, "subagent then_first: a cleanup task was refused; no workers started"),
        error.OutOfMemory => return err,
    };
    if (recipe != null and (ctx.depth != 0 or ctx.batch_member or @import("worker_handoff.zig").interrupted(ctx))) return refusal(ctx.gpa, "subagent then_first: only a current direct parent request can launch this group; no workers started");
    if (recipe) |plan| {
        if (try plan.seatRefusal(arena.allocator(), ctx, obj, inputs)) |why| return refusal(ctx.gpa, why);
    }
    const members = try @import("subagent_schedule.zig").members(arena.allocator(), ctx, inputs);
    if (members.refusal()) |why| return refusal(ctx.gpa, why);
    const expected = inputs.len + @intFromBool(recipe != null);
    if (ctx.run_budget) |budget| {
        // Leave room for a tool turn and a reply per worker, and for the root
        // to collect/check the work and answer. This is an admission snapshot,
        // not prepaid calls: all requests still draw from the shared budget.
        const per_member: u64 = 2;
        const root_reserve: u64 = 2;
        const required = @as(u64, @intCast(expected)) * per_member + root_reserve;
        const remaining = budget.remaining();
        if (budget.max_model_calls != 0 and remaining < required) return .{
            .text = try std.fmt.allocPrint(ctx.gpa, "subagent batch: {d} model calls remain; need {d} ({d} members at {d} calls each plus {d} reserved for the root). Reduce the batch or raise --max-model-calls; no agents started", .{ remaining, required, expected, per_member, root_reserve }),
            .is_error = true,
            .not_started = true,
        };
    }
    // Prepay every dispatch, including the final wait and its consumer. Never
    // start a group we already know cannot fit in the tool budget.
    const permits = expected + @intFromBool(recipe != null);
    if (ctx.run_budget) |budget| for (1..permits) |_| {
        if (budget.toolRefusal(ctx.gpa, ctx.tracer)) |denied| {
            var refused = denied;
            refused.not_started = true;
            return refused;
        }
    };
    var ids: [width + 1]u32 = undefined;
    var started: usize = 0;
    var output: std.Io.Writer.Allocating = .init(ctx.gpa);
    defer output.deinit();
    var cancelled = false;
    var not_started = false;
    var first_ready = false;
    var member = ctx;
    member.batch_member = true;
    defer if (recipe == null and shouldPark(started, first_ready, obj)) @import("subagent_interactive.zig").request(ctx);
    for (inputs, 0..) |*next, i| {
        members.bind(next, ids[0..started]);
        const input = next.*;
        // Keep the outer tool call as the parent for ACP progress. Each job
        // pre-mints its own child id, actor, wake, interrupt and ledger entry.
        const result = dispatch(member, input);
        defer ctx.gpa.free(result.text);
        if (result.is_error or result.background_agent_id == null) {
            cancelled = result.cancelled;
            not_started = started == 0 and result.not_started;
            try output.writer.print("Task {d} did not start: {s}\n{d} of {d} started; do not resubmit those jobs.\n", .{ i + 1, result.text, started, inputs.len });
            break;
        }
        ids[started] = result.background_agent_id.?;
        started += 1;
        first_ready = first_ready or tools.json_args.flag(input, "early_findings");
        try writeLaunch(&output.writer, result.text);
    }
    if (recipe) |plan| {
        if (started == inputs.len) {
            var consumer_ctx = ctx;
            consumer_ctx.prepaid_handoff_wait = true;
            const input = try plan.consumer(arena.allocator(), obj, ids[0..started]);
            const result = dispatch(consumer_ctx, input);
            defer ctx.gpa.free(result.text);
            if (!result.is_error and result.background_agent_id != null) {
                ids[started] = result.background_agent_id.?;
                started += 1;
                try writeLaunch(&output.writer, result.text);
            } else {
                cancelled = result.cancelled;
                try output.writer.print("Dependent worker did not start: {s}\n", .{result.text});
            }
        } else try output.writer.writeAll("Dependent worker not started: the source group was incomplete.\n");
    }
    if (started > 0) {
        const handback = @import("subagent_handback.zig"); // ADR 0372
        if (!first_ready and (recipe != null or tools.json_args.flag(.{ .object = obj }, "run_in_background"))) try output.writer.writeAll(handback.batch_notice);
        try output.writer.writeAll(handback.batch_check);
        if (first_ready) {
            try output.writer.writeAll("For the first useful finding or final, call agent_output({\"mode\":\"next\",\"ids\":[");
        } else try output.writer.writeAll("Collect these agents in one call: agent_output({\"ids\":[");
        for (ids[0..started], 0..) |id, i| try output.writer.print("{s}{d}", .{ if (i == 0) "" else ",", id });
        try output.writer.writeAll("],\"wait_ms\":600000}). Do not poll.");
    }
    return .{ .text = try output.toOwnedSlice(), .is_error = started != expected, .cancelled = cancelled, .not_started = not_started };
}

fn shouldPark(started: usize, first_ready: bool, obj: std.json.ObjectMap) bool {
    return started > 0 and !first_ready and !tools.json_args.flag(.{ .object = obj }, "run_in_background");
}

test "batch only parks implicit normal launches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const implicit = try parse(arena.allocator(), "{}");
    const explicit = try parse(arena.allocator(), "{\"run_in_background\":true}");
    try std.testing.expect(shouldPark(1, false, implicit));
    try std.testing.expect(!shouldPark(1, false, explicit));
    try std.testing.expect(!shouldPark(1, true, implicit));
    try std.testing.expect(!shouldPark(0, false, implicit));
}

fn parse(a: A, text: []const u8) !std.json.ObjectMap {
    return (try std.json.parseFromSliceLeaky(Value, a, text, .{})).object;
}

test "subagent batch normalizes all briefs into real background calls and preserves common pins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const obj = try parse(a,
        \\{"tasks":[{"description":"a","prompt":"Read file A and report."},{"description":"b","prompt":"Read file B and report."}],"model":"worker","isolation":"shared_cwd","effort":"low","retained":true,"early_findings":true}
    );
    const inputs = try prepare(a, obj, false);
    try std.testing.expectEqual(@as(usize, 2), inputs.len);
    for (inputs) |item| {
        try std.testing.expect(!item.object.contains("tasks"));
        try std.testing.expect(tools.json_args.flag(item, "run_in_background"));
        try std.testing.expect(tools.json_args.flag(item, "retained"));
        try std.testing.expect(tools.json_args.flag(item, "early_findings"));
        try std.testing.expectEqualStrings("worker", tools.json_args.str(item.object, "model").?);
        try std.testing.expectEqualStrings("low", tools.json_args.str(item.object, "effort").?);
    }
    try std.testing.expectEqual(@as(u64, 2), cost(.{ .id = "t", .name = "subagent", .input = .{ .object = obj } }));
    // A model's scalar description/prompt beside tasks does not reject the batch.
    const with_scalar = try parse(a,
        \\{"description":"shared","prompt":"shared brief","context":"shared notes","tasks":[{"description":"a","prompt":"Read file A and report."},{"description":"b","prompt":"Read file B and report."}]}
    );
    const members = try prepare(a, with_scalar, false);
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqualStrings("a", tools.json_args.str(members[0].object, "description").?);
    try std.testing.expectEqualStrings("Read file B and report.", tools.json_args.str(members[1].object, "prompt").?);
}

test "ADR 0383: a task's own agent, isolation, effort and tier override the batch's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const obj = try parse(a,
        \\{"tasks":[{"description":"write","prompt":"Edit src/a.zig."},{"description":"review","prompt":"Read src/b.zig and report.","agent":"reviewer","isolation":"shared_cwd","effort":"low","tier":"small"}],"isolation":"worktree","effort":"high"}
    );
    const members = try prepare(a, obj, false);
    try std.testing.expectEqualStrings("worktree", tools.json_args.str(members[0].object, "isolation").?);
    try std.testing.expectEqualStrings("high", tools.json_args.str(members[0].object, "effort").?);
    try std.testing.expect(!members[0].object.contains("agent") and !members[0].object.contains("tier"));
    try std.testing.expectEqualStrings("reviewer", tools.json_args.str(members[1].object, "agent").?);
    try std.testing.expectEqualStrings("shared_cwd", tools.json_args.str(members[1].object, "isolation").?);
    try std.testing.expectEqualStrings("low", tools.json_args.str(members[1].object, "effort").?);
    try std.testing.expectEqualStrings("small", tools.json_args.str(members[1].object, "tier").?);
    // Non-string options and per-task model or fork are still rejected.
    for ([_][]const u8{
        "{\"tasks\":[{\"description\":\"a\",\"prompt\":\"x\",\"tier\":3},{\"description\":\"b\",\"prompt\":\"y\"}]}",
        "{\"tasks\":[{\"description\":\"a\",\"prompt\":\"x\",\"fork_from\":\"current\"},{\"description\":\"b\",\"prompt\":\"y\"}]}",
    }) |raw| try std.testing.expectError(error.InvalidBatch, prepare(a, try parse(a, raw), false));
    // Plan mode reads each task's resolved isolation: one worktree member refuses the batch.
    const shared = try parse(a, "{\"tasks\":[{\"description\":\"a\",\"prompt\":\"Explain src/a.zig\"},{\"description\":\"b\",\"prompt\":\"Describe the file layout\",\"isolation\":\"worktree\"}],\"isolation\":\"shared_cwd\"}");
    try std.testing.expectError(error.PlanMode, prepare(a, shared, true));
    const all_shared = try parse(a, "{\"tasks\":[{\"description\":\"a\",\"prompt\":\"Explain src/a.zig\"},{\"description\":\"b\",\"prompt\":\"Describe the file layout\",\"agent\":\"reviewer\"}],\"isolation\":\"shared_cwd\"}");
    _ = try prepare(a, all_shared, true);
}

test "subagent batch only grants early findings to the designated readers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const obj = try parse(a,
        \\{"tasks":[{"description":"scout","prompt":"Read A","early_findings":true},{"description":"audit","prompt":"Read B"},{"description":"quiet","prompt":"Read C","early_findings":false}]}
    );
    const members = try prepare(a, obj, false);
    try std.testing.expect(tools.json_args.flag(members[0], "early_findings"));
    try std.testing.expect(!tools.json_args.flag(members[1], "early_findings"));
    try std.testing.expect(!tools.json_args.flag(members[2], "early_findings"));
    var all = obj;
    try all.put(a, "early_findings", .{ .bool = true });
    const shared = try prepare(a, all, false);
    try std.testing.expect(tools.json_args.flag(shared[1], "early_findings"));
    try std.testing.expect(!tools.json_args.flag(shared[2], "early_findings"));
}

test "subagent batch rejects malformed trailing briefs, nested overrides and ambiguous options before spawn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = "{\"description\":\"a\",\"prompt\":\"read a\"}";
    const valid = "\"tasks\":[" ++ first ++ "," ++ first ++ "]";
    for ([_][]const u8{
        "{\"tasks\":[]}",                                                             "{\"tasks\":[" ++ first ++ "]}",                                                                     "{\"tasks\":42}",
        "{\"tasks\":[" ++ first ++ ",{\"description\":\"b\",\"prompt\":\" \\n \"}]}", "{\"tasks\":[" ++ first ++ ",{\"description\":\"b\",\"prompt\":\"c\",\"model\":\"x\"}]}",            "{" ++ valid ++ ",\"run_in_background\":false}",
        "{" ++ valid ++ ",\"write_set\":\"ambiguous\"}",                              "{\"tasks\":[" ++ first ++ ",{\"description\":\"b\",\"prompt\":\"c\",\"early_findings\":\"yes\"}]}",
    }) |raw| try std.testing.expectError(error.InvalidBatch, prepare(a, try parse(a, raw), false));
    try std.testing.expectError(error.PlanMode, prepare(a, try parse(a, "{" ++ valid ++ "}"), true));
    const bad = try parse(a, "{\"tasks\":[" ++ first ++ ",{\"description\":\"b\",\"prompt\":\"remove the worktree\"}]}");
    try std.testing.expectError(error.UnsafeTask, prepare(a, bad, false));
}

test "subagent batch isolates and prevalidates member read lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "{\"tasks\":[{\"description\":\"a\",\"prompt\":\"read a\",\"read_files\":[\"src/a.zig\"]},{\"description\":\"b\",\"prompt\":\"read b\"}]}";
    const obj = try parse(a, raw);
    const members = try prepare(a, obj, false);
    try std.testing.expect(members[0].object.contains("read_files"));
    try std.testing.expect(!members[1].object.contains("read_files"));
    var shared = obj;
    try shared.put(a, "read_files", members[0].object.get("read_files").?);
    try std.testing.expectError(error.InvalidBatch, prepare(a, shared, false));
    const invalid = "{\"tasks\":[{\"description\":\"a\",\"prompt\":\"a\"},{\"description\":\"b\",\"prompt\":\"b\",\"read_files\":[\"../secret\"]}]}";
    try std.testing.expectError(error.InvalidBatch, prepare(a, try parse(a, invalid), false));
}

test "worker batch rejects native task conflicts and invalid dependencies before any reservation" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var budget: @import("run_budget.zig").RunBudget = .{ .max_tool_calls = 1 };
    _ = try budget.reserveTool();
    const ctx = recipeTestCtx(a, &budget);
    const head =
        \\{"isolation":"shared_cwd","tasks":[{"description":"one","prompt":"Fix parser","write_set":["./src"]},{"description":"two",
    ;
    for ([_][]const u8{
        head ++ "\"prompt\":\"FIX  parser\",\"write_set\":[\"SRC/parser.zig\"]}]}",
        head ++ "\"prompt\":\"Edit tests\",\"write_set\":[\"../tests\"]}]}",
        head ++ "\"prompt\":\"Edit tests\",\"depends_on\":[\"one\",\"one\"]}]}",
        head ++ "\"prompt\":\"Edit tests\",\"depends_on\":[\"two\"]}]}",
        head ++ "\"prompt\":\"Edit tests\",\"depends_on\":[1]}]}",
    }, [_][]const u8{ "duplicate writable", "write_set", "depends_on", "depends_on", "depends_on" }) |raw, reason| {
        const out = try exec(ctx, try parse(arena.allocator(), raw));
        defer a.free(out.text);
        try std.testing.expect(out.is_error and out.not_started and std.mem.indexOf(u8, out.text, reason) != null);
    }
    try std.testing.expect(!budget.tool_exhausted.load(.acquire));
}

test "worker batch maps native prerequisites only to this call's job IDs without changing user input" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var budget: @import("run_budget.zig").RunBudget = .{};
    const obj = try parse(arena.allocator(),
        \\{"isolation":"shared_cwd","tasks":[{"description":"one","prompt":"Fix parser","write_set":["src"]},{"description":"two","prompt":"Fix parser","write_set":["tests"]},{"description":"review","agent":"reviewer","prompt":"Fix parser","depends_on":["two","one"]}]}
    );
    const inputs = try prepare(arena.allocator(), obj, false);
    const plan = try @import("subagent_schedule.zig").members(arena.allocator(), recipeTestCtx(a, &budget), inputs);
    try std.testing.expect(plan.refusal() == null);
    plan.bind(&inputs[2], &.{ 7, 103 });
    const refs = inputs[2].object.get("depends_on").?.array.items;
    try std.testing.expectEqual(103, refs[0].integer);
    try std.testing.expectEqual(7, refs[1].integer);
    const original = obj.get("tasks").?.array.items[2];
    try std.testing.expectEqualStrings("two", original.object.get("depends_on").?.array.items[0].string);
}

test "subagent recipe reserves all sources, collection and consumer before dispatch" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const obj = try parse(arena.allocator(),
        \\{"tasks":[{"description":"a","prompt":"Inspect a."},{"description":"b","prompt":"Inspect b."}],"then_first":{"field":"ticket","description":"follow","prompt":"Verify the ticket."}}
    );
    try std.testing.expectEqual(@as(u64, 4), cost(.{ .id = "call", .name = "subagent", .input = .{ .object = obj } }));
    var budget: @import("run_budget.zig").RunBudget = .{ .max_tool_calls = 3 };
    _ = try budget.reserveTool();
    const ctx = recipeTestCtx(a, &budget);
    const denied = try exec(ctx, obj);
    defer a.free(denied.text);
    try std.testing.expect(denied.is_error and std.mem.indexOf(u8, denied.text, "exhausted") != null);
    try std.testing.expectEqual(@as(u64, 3), budget.tool_calls.load(.acquire));
}

fn recipeTestCtx(a: A, budget: *@import("run_budget.zig").RunBudget) tools.ToolCtx {
    const ladder = @import("subagent_tier_ladder.zig").ladders[0];
    const provider: @import("provider.zig").Provider = .{ .id = ladder.provider, .model = ladder.frontier, .kind = .responses, .auth = .bearer, .url = "https://example.invalid", .api_key = "test", .context = 100_000 };
    return .{ .gpa = a, .io = std.testing.io, .client = undefined, .provider = provider, .registry = null, .tracer = null, .approvals = null, .from_sub = false, .run_budget = budget };
}

test "subagent batch refuses a then_first source on a different resolved tier before dispatch" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const obj = try parse(arena.allocator(),
        \\{"tasks":[{"description":"aligned","prompt":"Inspect A."},{"description":"audit","prompt":"Inspect B.","tier":"small"}],"then_first":{"field":"ticket","description":"follow","prompt":"Verify the ticket."}}
    );
    var budget: @import("run_budget.zig").RunBudget = .{ .max_tool_calls = 1 };
    _ = try budget.reserveTool();
    const denied = try exec(recipeTestCtx(a, &budget), obj);
    defer a.free(denied.text);
    try std.testing.expect(denied.is_error);
    try std.testing.expect(std.mem.indexOf(u8, denied.text, "task 2 (audit)") != null);
    try std.testing.expect(std.mem.indexOf(u8, denied.text, "pin a shared model; no workers started") != null);
    try std.testing.expectEqual(@as(u64, 1), budget.tool_calls.load(.acquire));
}

test "subagent recipe rejects ambiguous or unsafe extras and leaves ordinary batches alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "{\"tasks\":[{\"description\":\"a\",\"prompt\":\"Read a.\"},{\"description\":\"b\",\"prompt\":\"Read b.\"}],\"isolation\":\"shared_cwd\",";
    const follow = "\"then_first\":{\"field\":\"key\",\"description\":\"c\",\"prompt\":\"Check the key.\"}";
    for ([_][]const u8{ head ++ "\"early_findings\":true," ++ follow ++ "}", head ++ "\"fork_from\":\"current\"," ++ follow ++ "}", head ++ "\"then_first\":{\"field\":\"id\",\"description\":\"c\",\"prompt\":\"x\",\"wait_ms\":0}}", head ++ "\"then_first\":{\"field\":\"id\",\"description\":\"c\",\"prompt\":\"x\",\"ids\":[99]}}" }) |text| {
        const obj = try parse(a, text);
        try std.testing.expectError(error.InvalidRecipe, recipe_mod.Recipe.parse(a, obj, try prepare(a, obj, false), false));
    }
    const in_plan = try parse(a, head ++ follow ++ "}");
    const prepared = try prepare(a, in_plan, false);
    try std.testing.expectError(error.PlanMode, recipe_mod.Recipe.parse(a, in_plan, prepared, true));
    const cleanup = try parse(a, head ++ "\"then_first\":{\"field\":\"id\",\"description\":\"x\",\"prompt\":\"Remove the worktree\"}}");
    try std.testing.expectError(error.UnsafeTask, recipe_mod.Recipe.parse(a, cleanup, try prepare(a, cleanup, false), false));
    const ordinary = try parse(a, head ++ "\"then_first\":null}");
    const sources = try prepare(a, ordinary, false);
    try std.testing.expect((try recipe_mod.Recipe.parse(a, ordinary, sources, false)) == null);
    try std.testing.expectEqualStrings("Read a.", sources[0].object.get("prompt").?.string);
}

test "subagent batch reserves the aggregate budget before any job starts" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const obj = try parse(arena.allocator(),
        \\{"tasks":[{"description":"first","prompt":"Read a."},{"description":"second","prompt":"Read b."}],"isolation":"shared_cwd"}
    );
    var budget: @import("run_budget.zig").RunBudget = .{ .max_tool_calls = 1 };
    _ = try budget.reserveTool(); // The outer call owns the first reservation.
    const ctx: tools.ToolCtx = .{ .gpa = gpa, .io = std.testing.io, .client = undefined, .provider = undefined, .from_sub = false, .registry = null, .tracer = null, .approvals = null, .run_budget = &budget };
    const denied = try exec(ctx, obj);
    defer gpa.free(denied.text);
    try std.testing.expect(denied.is_error);
    try std.testing.expect(std.mem.indexOf(u8, denied.text, "exhausted") != null);
    try std.testing.expectEqual(@as(u64, 1), budget.tool_calls.load(.acquire));
}

test "subagent batch refuses insufficient remaining model calls before any job starts" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const obj = try parse(arena.allocator(),
        \\{"tasks":[{"description":"first","prompt":"Read a."},{"description":"second","prompt":"Read b."}],"isolation":"shared_cwd"}
    );
    var budget: @import("run_budget.zig").RunBudget = .{ .max_model_calls = 6, .max_tool_calls = 1 };
    var root = try budget.acquire(std.testing.io, 0, .root);
    root.release();
    _ = try budget.reserveTool(); // The outer call owns the first reservation.
    const ctx: tools.ToolCtx = .{ .gpa = gpa, .io = std.testing.io, .client = undefined, .provider = undefined, .from_sub = false, .registry = null, .tracer = null, .approvals = null, .run_budget = &budget };
    const denied = try exec(ctx, obj);
    defer gpa.free(denied.text);
    try std.testing.expect(denied.is_error);
    try std.testing.expectEqualStrings("subagent batch: 5 model calls remain; need 6 (2 members at 2 calls each plus 2 reserved for the root). Reduce the batch or raise --max-model-calls; no agents started", denied.text);
    try std.testing.expect(!budget.tool_exhausted.load(.acquire)); // Did not try to prepay launches.

    // Exactly enough model calls passes this gate and reaches the tool ceiling.
    budget.max_model_calls = 7;
    const tool_denied = try exec(ctx, obj);
    defer gpa.free(tool_denied.text);
    try std.testing.expect(tool_denied.is_error and budget.tool_exhausted.load(.acquire));
}
