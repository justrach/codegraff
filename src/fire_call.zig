//! Direct Fire calls use the same approval and hook policy as a shell run,
//! but the display command is never parsed or executed by a shell.
const std = @import("std");
const tools = @import("tools.zig");
const fire = @import("fire_tools.zig");
const fire_pipe = @import("fire_pipe.zig");
const jobs = @import("jobs.zig");
const bash = @import("exec_bash.zig");
const ToolSpec = @import("schema.zig").ToolSpec;

const schema =
    \\{"type":"object","properties":{"args":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":128}},"required":["args"],"additionalProperties":false}
;

pub const read_only_specs = [_]ToolSpec{
    .{ .name = "fgrep", .desc = "Prefer over shell grep for simple text searches: flags, pattern, file(s). Basic regex; -E for a|b, grouping or +, -F literal, -P Perl, -n line numbers, -c count. Use codedb for indexed source.", .schema = schema },
    .{ .name = "ffd", .desc = "Prefer over shell fd for file searches: flags, pattern, directory. -g for a filename glob.", .schema = schema },
    .{ .name = "fdu", .desc = "Prefer over shell du for disk usage: flags, paths. -s for totals.", .schema = schema },
    .{ .name = "fjq", .desc = "Prefer over shell jq for JSON files: flags, filter, file. -r for raw strings.", .schema = schema },
    fire_pipe.spec,
};

const fawk_spec = ToolSpec{ .name = "fawk", .desc = "Prefer over shell awk for simple text processing: flags, program, file. Pass the program as one argument without shell quotes.", .schema = schema };

pub const specs = read_only_specs ++ [_]ToolSpec{fawk_spec};

pub fn isTool(name: []const u8) bool {
    for (specs) |spec| if (std.mem.eql(u8, name, spec.name)) return true;
    return false;
}

pub fn isReadOnlyTool(name: []const u8) bool {
    for (read_only_specs) |spec| if (std.mem.eql(u8, name, spec.name)) return true;
    return false;
}

pub fn available() bool {
    return fire.directory() != null and !@import("unharnessed_mode.zig").enabled();
}

pub fn catalogSpecs(plan_mode: bool) []const ToolSpec {
    if (!available()) return &.{};
    return if (plan_mode) &read_only_specs else &specs;
}

pub fn refusal(call: tools.ToolCall, restricted: bool) ?[]const u8 {
    if (std.mem.eql(u8, call.name, "fire_pipe")) return fire_pipe.refusal(call, restricted);
    if (@import("no_local_tools.zig").enabled) return @import("no_local_tools.zig").refusal_text;
    if (!available() or !isTool(call.name)) return "Direct Fire tools require an enabled, verified bundle.";
    if (restricted and !isReadOnlyTool(call.name)) return "Direct fawk requires an unrestricted root session; read-only Fire tools (fgrep, ffd, fdu, fjq) stay available.";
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

fn readOnlyArgCheck(call: tools.ToolCall) ?bool {
    if (std.mem.eql(u8, call.name, "fire_pipe")) return fire_pipe.readOnlyArgCheck(call);
    if (!isReadOnlyTool(call.name)) return null;
    if (!call.args_ok or call.input != .object or call.input.object.count() != 1) return null;
    const args = call.input.object.get("args") orelse return null;
    if (args != .array or args.array.items.len == 0 or args.array.items.len > 128) return null;
    const policy = @import("harness_policy.zig");
    var has_external = false;
    var past_dash_dash = false;
    for (args.array.items) |item| {
        if (item != .string) return null;
        const arg = item.string;
        for (arg) |c| if (std.ascii.isControl(c)) return null;
        if (!past_dash_dash and std.mem.eql(u8, arg, "--")) {
            past_dash_dash = true;
            continue;
        }
        if (!past_dash_dash) {
            if (std.mem.eql(u8, call.name, "fgrep") and
                (std.mem.eql(u8, arg, "--pre") or std.mem.startsWith(u8, arg, "--pre=")))
                return null;
            if (std.mem.eql(u8, call.name, "ffd") and
                (std.mem.eql(u8, arg, "-x") or std.mem.eql(u8, arg, "--exec") or
                    std.mem.eql(u8, arg, "--exec-batch") or std.mem.startsWith(u8, arg, "--exec=") or
                    std.mem.startsWith(u8, arg, "--exec-batch=")))
                return null;
        }
        if (!std.mem.eql(u8, arg, "-") and policy.flaggedPath(arg) != null) has_external = true;
    }
    return has_external;
}

pub fn isReadOnlyInCwd(call: tools.ToolCall) bool {
    return (readOnlyArgCheck(call) orelse return false) == false;
}

pub fn isReadOnlyExternal(call: tools.ToolCall) bool {
    return (readOnlyArgCheck(call) orelse return false) == true;
}

/// For approval, show simple paths verbatim so path and source guards still
/// see them. Quote complex arguments for display only. Call after refusal().
pub fn forPolicy(arena: std.mem.Allocator, call: tools.ToolCall) !tools.ToolCall {
    if (std.mem.eql(u8, call.name, "fire_pipe")) return fire_pipe.forPolicy(arena, call);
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
    if (std.mem.eql(u8, call.name, "fire_pipe")) return fire_pipe.exec(ctx, call);
    const gpa = ctx.gpa;
    if (refusal(call, ctx.from_sub or ctx.read_only_shell or @import("main.zig").plan_mode)) |why| return .{ .text = try gpa.dupe(u8, why), .is_error = true };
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

pub fn formatResult(gpa: std.mem.Allocator, name: []const u8, run: jobs.CappedRun) !tools.ToolOutput {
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

test "fire_call: read-only Fire tools stay available in plan, subagent, and lean modes while fawk stays restricted" {
    const testing = std.testing;
    const prev_dir = fire.setTestDir("/tmp/test-fire");
    defer _ = fire.setTestDir(prev_dir);
    const no_local = @import("no_local_tools.zig");
    const saved_lean = no_local.lean;
    const saved_local = no_local.enabled;
    defer {
        no_local.lean = saved_lean;
        no_local.enabled = saved_local;
    }
    no_local.enabled = false;
    no_local.lean = true;
    try testing.expect(available());
    try testing.expectEqual(@as(usize, 5), catalogSpecs(true).len);
    try testing.expectEqual(@as(usize, 6), catalogSpecs(false).len);
    try testing.expect(no_local.leanKeeps("fgrep"));
    try testing.expect(no_local.leanKeeps("ffd"));
    try testing.expect(no_local.leanKeeps("fawk"));
    try testing.expect(no_local.leanKeeps("fire_pipe"));
    _ = fire.setTestDir(null);
    try testing.expect(!no_local.leanKeeps("fgrep"));
    _ = fire.setTestDir("/tmp/test-fire");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const mk = struct {
        fn call(al: std.mem.Allocator, name: []const u8, json: []const u8) tools.ToolCall {
            return .{ .id = "t", .name = name, .input = std.json.parseFromSliceLeaky(std.json.Value, al, json, .{}) catch unreachable };
        }
    }.call;

    const grep_pipe = mk(a, "fgrep", "{\"args\":[\"-En\",\"foo|bar\",\"src\"]}");
    try testing.expect(refusal(grep_pipe, true) == null);
    try testing.expect(isReadOnlyInCwd(grep_pipe));
    try testing.expect(!isReadOnlyExternal(grep_pipe));

    const grep_ext = mk(a, "fgrep", "{\"args\":[\"-n\",\"foo\",\"/etc/hosts\"]}");
    try testing.expect(!isReadOnlyInCwd(grep_ext));
    try testing.expect(isReadOnlyExternal(grep_ext));

    const grep_pre = mk(a, "fgrep", "{\"args\":[\"--pre=sh\",\"foo\",\"src\"]}");
    try testing.expect(!isReadOnlyInCwd(grep_pre));
    try testing.expect(!isReadOnlyExternal(grep_pre));

    const ffd_exec = mk(a, "ffd", "{\"args\":[\"-x\",\"rm\",\"src\"]}");
    try testing.expect(!isReadOnlyInCwd(ffd_exec));
    try testing.expect(!isReadOnlyExternal(ffd_exec));

    const fawk_call = mk(a, "fawk", "{\"args\":[\"{print $1}\",\"src/a\"]}");
    try testing.expect(refusal(fawk_call, true) != null);
    try testing.expect(refusal(fawk_call, false) == null);
    try testing.expect(!isReadOnlyInCwd(fawk_call));
    try testing.expect(!isReadOnlyExternal(fawk_call));

    const pipe_ro = mk(a, "fire_pipe", "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-F\",\"x\",\"src\"]},{\"tool\":\"fjq\",\"args\":[\"-s\",\"length\"]}]}");
    try testing.expect(refusal(pipe_ro, true) == null);
    try testing.expect(isReadOnlyInCwd(pipe_ro));
    try testing.expect(!isReadOnlyExternal(pipe_ro));

    const pipe_ext = mk(a, "fire_pipe", "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-F\",\"x\",\"/etc/hosts\"]}]}");
    try testing.expect(!isReadOnlyInCwd(pipe_ext));
    try testing.expect(isReadOnlyExternal(pipe_ext));

    no_local.enabled = true;
    try testing.expect(refusal(grep_pipe, false) != null);
    try testing.expect(refusal(pipe_ro, false) != null);
}
