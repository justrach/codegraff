//! ADR 0406. A process chooses one frozen worker policy before either frontend starts.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const schema = @import("schema.zig");
const Provider = @import("provider.zig").Provider;
const rlm = @import("rlm.zig");

pub const Policy = enum {
    native_v1,
    batch_v1,
    context_v1,

    pub fn parse(value: ?[]const u8) ?Policy {
        const name = value orelse return .batch_v1;
        if (std.mem.eql(u8, name, "native-v1")) return .native_v1;
        if (std.mem.eql(u8, name, "batch-v1")) return .batch_v1;
        if (std.mem.eql(u8, name, "context-v1")) return .context_v1;
        return null;
    }
};

pub var active: Policy = .batch_v1;

pub fn eligible(agent: *const Agent) bool {
    return @import("build_options").extras and active != .native_v1 and agent.sub and !agent.read_only and
        !agent.text_only and !agent.synthesis.enabled and rlm.available and !@import("no_local_tools.zig").enabled;
}

pub fn allows(name: []const u8) bool {
    for ([_][]const u8{ "read_file", "edit_file", "write_file", "shell", "bash" }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return @import("fire_call.zig").isReadOnlyTool(name);
}

const description = "Worker-local ordered batch. Bindings last one call only. Up to 12 statements. Use read_file, edit_file, write_file, bash only. Stop on error or pending; verify the result." ++ rlm.repair_example;
const input =
    \\{"type":"object","properties":{"code":{"type":"string","description":"One assignment per line, literal or bound arguments. Finish with print(name, ...)."}},"required":["code"]}
;

/// Built again on resume/catalog refresh. No shared worker state or root-only host functions.
pub fn append(agent: *const Agent, base: []const u8) []const u8 {
    if (!eligible(agent)) return base;
    return withBatch(agent.arena, agent.provider.kind, base) catch base;
}

fn withBatch(arena: std.mem.Allocator, kind: Provider.Kind, base: []const u8) ![]const u8 {
    const head = std.mem.trimEnd(u8, base, " \r\n\t");
    if (head.len < 2 or head[head.len - 1] != ']' or std.mem.indexOf(u8, head, "\"rlm\"") != null) return base;
    var aw = std.Io.Writer.Allocating.init(arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    if (kind == .responses) {
        try schema.writeEagerResponsesEntry(&s, "rlm", description, .{ .raw = input });
    } else try schema.writeToolEntry(&s, kind, "rlm", description, .{ .raw = input });
    const comma: []const u8 = if (head.len == 2) "" else ",";
    return std.fmt.allocPrint(arena, "{s}{s}{s}]", .{ head[0 .. head.len - 1], comma, aw.writer.buffered() });
}

test "worker policy: catalogs expose only a call-local batch on every wire" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    for (std.enums.values(Provider.Kind)) |kind| {
        const base = schema.subToolsJson(kind, false);
        const built = try withBatch(a, kind, base);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, built, .{});
        try std.testing.expect(parsed.array.items.len > 1);
        try std.testing.expect(std.mem.indexOf(u8, built, "Worker-local ordered batch") != null);
        try std.testing.expectEqualStrings(built, try withBatch(a, kind, built));
    }
    try std.testing.expect(Policy.parse("unexpected") == null);
    try std.testing.expectEqual(Policy.batch_v1, Policy.parse(null).?);
    try std.testing.expect(allows("fire_pipe"));
    try std.testing.expect(allows("fgrep"));
    try std.testing.expect(!allows("fawk"));
}

const tools = @import("tools.zig");
const Gate = struct {
    fn check(_: *anyopaque, call: tools.ToolCall) ?tools.ToolOutput {
        if (!std.mem.eql(u8, call.name, "edit_file")) return null;
        return .{ .text = std.testing.allocator.dupe(u8, "edit denied") catch unreachable, .is_error = true };
    }
};

test "worker policy: scripts neither inherit nor replace parent bindings, and stop on denial" {
    var f = try @import("rlm_order_tests.zig").Fixture.init();
    defer f.deinit();
    const gpa = std.testing.allocator;
    const root = try f.run("shared = \"parent\"\nprint(shared)");
    defer gpa.free(root.text);
    var ctx = f.ctx();
    ctx.from_sub = true;
    ctx.worker_batch = true;
    ctx.host_gate = .{ .context = &f, .check = Gate.check };
    const batch = try rlm.runScript(ctx, "print(shared)\nshared = \"child\"\nprint(shared)");
    defer gpa.free(batch.text);
    try std.testing.expectEqualStrings("shared\nchild", batch.text);
    const next = try rlm.runScript(ctx, "print(shared)");
    defer gpa.free(next.text);
    try std.testing.expectEqualStrings("shared", next.text);
    const parent = try f.run("print(shared)");
    defer gpa.free(parent.text);
    try std.testing.expectEqualStrings("parent", parent.text);
    const denied = try rlm.runScript(ctx, "a = read_file(\"target.txt\")\ne = edit_file(path=\"target.txt\", old_string=\"old\", new_string=\"new\")\nx = bash(\"echo bad > marker\")");
    defer gpa.free(denied.text);
    try std.testing.expect(denied.is_error);
    try std.testing.expectEqualStrings("edit denied", denied.text);
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.openFile(std.testing.io, "marker", .{}));
    for ([_][]const u8{ "x = llm_query(\"task\")", "print(subagent(\"nested\"))", "a=1\nb=2\nc=3\nd=4\ne=5\nf=6\ng=7\nh=8\ni=9\nj=10\nk=11\nl=12\nm=13" }) |code| {
        const bad = try rlm.runScript(ctx, code);
        defer gpa.free(bad.text);
        try std.testing.expect(bad.is_error);
    }
    ctx.worker_batch = false;
    const off = try rlm.runScript(ctx, "print(\"should not run\")");
    defer gpa.free(off.text);
    try std.testing.expect(off.is_error);
}
