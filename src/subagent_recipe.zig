//! Turns a first-ready batch into ordinary source briefs and one after_first call.
//! Only the parent declares work. No jobs, waits or permission checks live here.
const std = @import("std");
const args = @import("json_args.zig");
const spawn = @import("subagent_spawn.zig");
const handoff = @import("worker_handoff.zig");
const brief = @import("subagent_brief.zig");
const A = std.mem.Allocator;
const Value = std.json.Value;
const Obj = std.json.ObjectMap;

pub fn present(obj: Obj) bool {
    return (obj.get("then_first") orelse .null) != .null;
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
