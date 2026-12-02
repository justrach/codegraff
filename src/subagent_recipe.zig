//! Turns a first-ready batch into ordinary source briefs and one after_first call.
//! Only the parent declares work. No jobs, waits or permission checks live here.
const std = @import("std");
const args = @import("json_args.zig");
const tools = @import("tools.zig");
const spawn = @import("subagent_spawn.zig");
const handoff = @import("worker_handoff.zig");
const brief = @import("subagent_brief.zig");
const A = std.mem.Allocator;
const Value = std.json.Value;
const Obj = std.json.ObjectMap;

pub fn present(obj: Obj) bool {
    return (obj.get("then_first") orelse .null) != .null;
}

fn resolvedSeat(a: A, base: @import("provider.zig").Provider, session_pinned: bool, obj: Obj) [32]u8 {
    const label = args.str(obj, "description").?;
    const niche = @import("fleet.zig").resolveNiche(obj);
    const cell: @import("route_policy.zig").Cell = .{ .role = @import("route_policy.zig").roleOf(label, niche) };
    const prompt = brief.fromInput(a, obj);
    defer brief.release(a, prompt);
    const ask = @import("vision_ask.zig").forSpawn(base, obj, session_pinned, cell, prompt.text);
    return handoff.seat(ask.pin.provider orelse base);
}

pub const Recipe = struct {
    field: []const u8,
    description: []const u8,
    prompt: []const u8,
    wait_ms: ?Value,

    /// Validate the entire shape, including the consumer, before any source starts.
    pub fn parse(a: A, obj: Obj, inputs: []Value, plan_mode: bool) !?Recipe {
        if (!present(obj)) return null;
        if (plan_mode) return error.PlanMode;
        const v = obj.get("then_first").?;
        if (v != .object or obj.contains("fork_from")) return error.InvalidRecipe;
        const field = args.str(v.object, "field") orelse return error.InvalidRecipe;
        const label = args.str(v.object, "description") orelse return error.InvalidRecipe;
        const task = args.str(v.object, "prompt") orelse return error.InvalidRecipe;
        const wait = v.object.get("wait_ms");
        if (v.object.count() != 3 + @as(usize, @intFromBool(wait != null)) or !handoff.validField(field) or
            std.mem.trim(u8, label, " \r\n\t").len == 0 or std.mem.trim(u8, task, " \r\n\t").len == 0) return error.InvalidRecipe;
        if (wait) |w| if (w != .null and (w != .integer or w.integer < 1 or w.integer > handoff.max_wait)) return error.InvalidRecipe;
        const result: Recipe = .{ .field = field, .description = label, .prompt = task, .wait_ms = wait };
        const declaration = try result.consumer(a, obj, &.{});
        if (spawn.isCleanupTask(label, brief.fromInput(a, declaration.object).text)) return error.UnsafeTask;
        for (inputs) |input| if (args.flag(input, "early_findings")) return error.InvalidRecipe;
        for (inputs) |*input| {
            const original = args.str(input.object, "prompt").?;
            const instructed = try std.fmt.allocPrint(a, "{s}\n\nReturn your final report as one JSON object (no markdown, at most 4096 bytes). Put the exact identifier in the string field \"{s}\" (1–128 ASCII letters, digits, '.', '_', ':' or '-'). Include other requested evidence in separate fields. If you cannot determine the identifier, omit it; never guess.", .{ original, field });
            try input.object.put(a, "prompt", .{ .string = instructed });
        }
        return result;
    }

    /// Resolve the same seats as scalar dispatch, without emitting spawn traces.
    /// Any source can finish first, so each must be compatible with the consumer.
    pub fn seatRefusal(self: Recipe, a: A, ctx: tools.ToolCtx, obj: Obj, inputs: []const Value) !?[]const u8 {
        const base = @import("subagent_run.zig").childProvider(ctx.provider, ctx.subagent_provider, ctx.subagent_cross_provider);
        const pinned = ctx.subagent_provider != null;
        const declaration = try self.consumer(a, obj, &.{});
        const target = resolvedSeat(a, base, pinned, declaration.object);
        for (inputs, 1..) |input, i| {
            const source = resolvedSeat(a, base, pinned, input.object);
            if (!std.mem.eql(u8, &source, &target)) {
                const message = "subagent then_first: task {d} ({s}) and its consumer must use the same model and credential route; align their tier and agent settings or pin a shared model; no workers started";
                return try std.fmt.allocPrint(a, message, .{ i, args.str(input.object, "description").? });
            }
        }
        return null;
    }

    /// Construct the same input as a direct scalar handoff. IDs come only from
    /// the source dispatches in this invocation, never from model text or labels.
    pub fn consumer(self: Recipe, a: A, obj: Obj, jobs: []const u32) !Value {
        var input: Value = .{ .object = .empty };
        var it = obj.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (std.mem.eql(u8, name, "tasks") or std.mem.eql(u8, name, "then_first") or std.mem.eql(u8, name, "early_findings")) continue;
            try input.object.put(a, name, entry.value_ptr.*);
        }
        var ids = std.json.Array.init(a);
        for (jobs) |id| try ids.append(.{ .integer = id });
        var after: Value = .{ .object = .empty };
        try after.object.put(a, "ids", .{ .array = ids });
        try after.object.put(a, "field", .{ .string = self.field });
        if (self.wait_ms) |w| if (w != .null) try after.object.put(a, "wait_ms", w);
        try input.object.put(a, "after_first", after);
        try input.object.put(a, "run_in_background", .{ .bool = true });
        try input.object.put(a, "description", .{ .string = self.description });
        try input.object.put(a, "prompt", .{ .string = self.prompt });
        return input;
    }
};
