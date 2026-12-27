//! Direct Fire calls use the same approval and hook policy as a shell run,
//! but the display command is never parsed or executed by a shell.
const std = @import("std");
const tools = @import("tools.zig");
const fire = @import("fire_tools.zig");
const jobs = @import("jobs.zig");
const bash = @import("exec_bash.zig");
const ToolSpec = @import("schema.zig").ToolSpec;

const schema =
    \\{"type":"object","properties":{"args":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":128}},"required":["args"],"additionalProperties":false}
;

pub const specs = [_]ToolSpec{
    .{ .name = "fgrep", .desc = "Prefer over shell grep for simple text searches: flags, pattern, file(s). Basic regex; -E for a|b, grouping or +, -F literal, -P Perl, -n line numbers, -c count. Use codedb for indexed source.", .schema = schema },
    .{ .name = "ffd", .desc = "Prefer over shell fd for file searches: flags, pattern, directory. -g for a filename glob.", .schema = schema },
    .{ .name = "fdu", .desc = "Prefer over shell du for disk usage: flags, paths. -s for totals.", .schema = schema },
    .{ .name = "fjq", .desc = "Prefer over shell jq for JSON files: flags, filter, file. -r for raw strings.", .schema = schema },
    .{ .name = "fawk", .desc = "Prefer over shell awk for simple text processing: flags, program, file. Pass the program as one argument without shell quotes.", .schema = schema },
};

pub fn isTool(name: []const u8) bool {
    for (specs) |spec| if (std.mem.eql(u8, name, spec.name)) return true;
    return false;
}

pub fn available() bool {
    return fire.directory() != null and !@import("main.zig").plan_mode and !@import("unharnessed_mode.zig").enabled();
}

pub fn refusal(call: tools.ToolCall, restricted: bool) ?[]const u8 {
    if (@import("no_local_tools.zig").enabled) return @import("no_local_tools.zig").refusal_text;
    if (!available() or restricted or !isTool(call.name)) return "Direct Fire tools require an enabled, verified bundle in an unrestricted root session.";
    const invalid = "Pass args as 1-128 separate strings without control characters, not a shell command.";
    if (!call.args_ok or call.input != .object or call.input.object.count() != 1) return invalid;
    const args = call.input.object.get("args") orelse return invalid;
    if (args != .array or args.array.items.len == 0 or args.array.items.len > 128) return invalid;
    for (args.array.items) |arg| {
        if (arg != .string) return invalid;
        for (arg.string) |c| if (std.ascii.isControl(c)) return invalid;
    }
    return null;
}

/// For approval, show simple paths verbatim so path and source guards still
/// see them. Quote complex arguments for display only. Call after refusal().
pub fn forPolicy(arena: std.mem.Allocator, call: tools.ToolCall) !tools.ToolCall {
    var buf: std.Io.Writer.Allocating = .init(arena);
    const w = &buf.writer;
    try w.writeAll(call.name);
    for (call.input.object.get("args").?.array.items) |arg| {
        try w.writeByte(' ');
        const plain = for (arg.string) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._/:=", c) == null) break false;
        } else arg.string.len > 0;
        if (plain) {
            try w.writeAll(arg.string);
        } else {
            try w.writeByte('\'');
            for (arg.string) |c| {
                if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
            }
            try w.writeByte('\'');
        }
    }
    var input: std.json.Value = .{ .object = .empty };
    try input.object.put(arena, "command", .{ .string = buf.written() });
    return .{ .id = call.id, .name = "shell", .input = input };
}

pub fn exec(ctx: tools.ToolCtx, call: tools.ToolCall) !tools.ToolOutput {
    const gpa = ctx.gpa;
    if (refusal(call, ctx.from_sub or ctx.read_only_shell)) |why| return .{ .text = try gpa.dupe(u8, why), .is_error = true };
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const policy = try forPolicy(a, call);
    if (tools.codedbGuard(ctx, policy) orelse tools.shellHookGate(ctx, policy, call.name) orelse @import("codedbpro_report.zig").licensedGate(ctx, policy)) |blocked| return blocked;

    const args = call.input.object.get("args").?.array.items;
    const argv = try a.alloc([]const u8, args.len + 1);
    const filename = if (@import("builtin").os.tag == .windows) try std.mem.concat(a, u8, &.{ call.name, ".exe" }) else call.name;
    argv[0] = try std.fs.path.join(a, &.{ fire.directory().?, filename });
    for (args, 1..) |arg, i| argv[i] = arg.string;
    var opts = jobs.toolRunOptions(ctx.agent_cwd);
    opts.keep_tail = true;
    const run = try jobs.runCappedWithOptions(gpa, ctx.io, argv, tools.bash_stdout_cap, tools.bash_stderr_cap, bash.subagent_deadline_ms, opts);
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    const out = try formatResult(gpa, call.name, run);
    tools.runShellPostHooks(ctx, policy, out, call.name);
    return out;
}

fn formatResult(gpa: std.mem.Allocator, name: []const u8, run: jobs.CappedRun) !tools.ToolOutput {
    // #2061: only direct fgrep uses status 1 for no selected lines. Preserve
    // output from -c and -L, including the normal capture limit notices.
    var result = run;
    if (std.mem.eql(u8, name, "fgrep") and run.term == .exited and run.term.exited == 1 and
        !run.cancelled and !run.timed_out and run.stderr.len == 0 and !run.stderr_truncated)
    {
        if (run.stdout.len == 0 and !run.stdout_truncated) return .{ .text = try gpa.dupe(u8, "No matches.") };
        result.term = .{ .exited = 0 };
    }
    return bash.formatCapped(gpa, name, result);
}
