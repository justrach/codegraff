//! Argv-only multi-stage pipelines across bundled Fire tools.
//! Stages run directly with zero shell parsing; intermediate stdout passes
//! through private temp files via stdin_file so large outputs never deadlock.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const tools = @import("tools.zig");
const fire = @import("fire_tools.zig");
const fire_call = @import("fire_call.zig");
const jobs = @import("jobs.zig");
const bash = @import("exec_bash.zig");
const ToolSpec = @import("schema.zig").ToolSpec;
const windows = builtin.os.tag == .windows;

pub const max_stages = 8;
pub const max_args = 128;
pub const max_glob_files = 2048;
pub const max_glob_exts = 8;
const glob_stdout_cap = 4 * 1024 * 1024;
const stage_stdout_cap = 8 * 1024 * 1024;

pub const spec = ToolSpec{
    .name = "fire_pipe",
    .desc = "Run 1-8 native Fire tools (fgrep,ffd,fdu,fjq,fawk) in one shell-free pipeline. Optional glob_ext(+dir) runs ffd and passes files to stage 0 (omit file args; never put ffd as stage 0). Prefer over shell pipelines/read loops for multi-file search, filtering, and aggregation (fjq -s, fawk -F ','/'\\t', fgrep -h).",
    .schema =
    \\{"type":"object","properties":{"stages":{"type":"array","minItems":1,"maxItems":8,"items":{"type":"object","properties":{"tool":{"type":"string","enum":["fgrep","ffd","fdu","fjq","fawk"]},"args":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":128}},"required":["tool","args"],"additionalProperties":false}},"glob_ext":{"type":"string","minLength":1,"maxLength":64},"dir":{"type":"string","minLength":1,"maxLength":512}},"required":["stages"],"additionalProperties":false}
    ,
};

const Stage = struct {
    tool: []const u8,
    args: []const Value,
};

const Parsed = struct {
    stages: []Stage,
    glob_ext: ?[]const u8,
    dir: ?[]const u8,
};

pub fn isFireToolName(name: []const u8) bool {
    for ([_][]const u8{ "fgrep", "ffd", "fdu", "fjq", "fawk" }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

pub fn isValidGlobExt(ext: []const u8) bool {
    if (ext.len == 0 or ext.len > 64) return false;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, ext, ',');
    while (it.next()) |seg| {
        if (seg.len == 0 or seg.len > 32 or seg[0] == '-') return false;
        for (seg) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
        }
        count += 1;
        if (count > max_glob_exts) return false;
    }
    return count > 0;
}

const invalid_msg = "Pass stages as 1-8 {tool, args} objects using Fire tools (fgrep, ffd, fdu, fjq, fawk), 1-128 non-control arg strings per stage, optional glob_ext (1-8 comma-separated [A-Za-z0-9._-] exts, max 64 chars), and optional dir (requires glob_ext, max 512 chars).";

pub fn isValidDir(dir: []const u8) bool {
    if (dir.len == 0 or dir.len > 512 or dir[0] == '-') return false;
    for (dir) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

fn parseCall(a: Allocator, call: tools.ToolCall) ?Parsed {
    if (!call.args_ok or call.input != .object) return null;
    const obj = call.input.object;
    var glob_ext: ?[]const u8 = null;
    if (obj.get("glob_ext")) |gv| {
        if (gv != .string or !isValidGlobExt(gv.string)) return null;
        glob_ext = gv.string;
    }
    var dir: ?[]const u8 = null;
    if (obj.get("dir")) |dv| {
        if (glob_ext == null or dv != .string or !isValidDir(dv.string)) return null;
        dir = dv.string;
    }
    const expected_keys: usize = 1 + @as(usize, if (glob_ext != null) 1 else 0) + @as(usize, if (dir != null) 1 else 0);
    if (obj.count() != expected_keys) return null;
    const stages_val = obj.get("stages") orelse return null;
    if (stages_val != .array) return null;
    const items = stages_val.array.items;
    if (items.len == 0 or items.len > max_stages) return null;

    const stages = a.alloc(Stage, items.len) catch return null;
    for (items, 0..) |item, i| {
        if (item != .object or item.object.count() != 2) return null;
        const tv = item.object.get("tool") orelse return null;
        const av = item.object.get("args") orelse return null;
        if (tv != .string or !isFireToolName(tv.string)) return null;
        if (av != .array or av.array.items.len == 0 or av.array.items.len > max_args) return null;
        for (av.array.items) |arg| {
            if (arg != .string) return null;
            for (arg.string) |c| if (std.ascii.isControl(c) and c != '\t') return null;
        }
        stages[i] = .{ .tool = tv.string, .args = av.array.items };
    }
    return .{ .stages = stages, .glob_ext = glob_ext, .dir = dir };
}

pub fn refusal(call: tools.ToolCall, restricted: bool) ?[]const u8 {
    if (@import("no_local_tools.zig").enabled) return @import("no_local_tools.zig").refusal_text;
    if (!fire_call.available()) return "Direct Fire tools require an enabled, verified bundle.";
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const parsed = parseCall(scratch.allocator(), call) orelse return invalid_msg;
    if (parsed.glob_ext != null and std.mem.eql(u8, parsed.stages[0].tool, "ffd")) {
        return "Do not put ffd as stage 0 when glob_ext is set; glob_ext already runs ffd and passes matching files to stage 0 (start with fjq, fawk, or fgrep).";
    }
    if (restricted) {
        for (parsed.stages) |stage| {
            if (std.mem.eql(u8, stage.tool, "fawk")) {
                return "fire_pipe with fawk requires an unrestricted root session; pipelines of read-only Fire tools (fgrep, ffd, fdu, fjq) stay available.";
            }
        }
    }
    return null;
}

pub fn readOnlyArgCheck(call: tools.ToolCall) ?bool {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const parsed = parseCall(scratch.allocator(), call) orelse return null;
    const policy = @import("harness_policy.zig");
    var has_external = if (parsed.dir) |d| policy.flaggedPath(d) != null else false;
    for (parsed.stages) |stage| {
        if (std.mem.eql(u8, stage.tool, "fawk")) return null;
        var past_dash_dash = false;
        for (stage.args) |item| {
            const arg = item.string;
            if (!past_dash_dash and std.mem.eql(u8, arg, "--")) {
                past_dash_dash = true;
                continue;
            }
            if (!past_dash_dash) {
                if (std.mem.eql(u8, stage.tool, "fgrep") and
                    (std.mem.eql(u8, arg, "--pre") or std.mem.startsWith(u8, arg, "--pre=")))
                    return null;
                if (std.mem.eql(u8, stage.tool, "ffd") and
                    (std.mem.eql(u8, arg, "-x") or std.mem.eql(u8, arg, "--exec") or
                        std.mem.eql(u8, arg, "--exec-batch") or std.mem.startsWith(u8, arg, "--exec=") or
                        std.mem.startsWith(u8, arg, "--exec-batch=")))
                    return null;
            }
            if (!std.mem.eql(u8, arg, "-") and policy.flaggedPath(arg) != null) has_external = true;
        }
    }
    return has_external;
}

pub fn writeDisplayArg(w: *std.Io.Writer, arg: []const u8) !void {
    try w.writeByte(' ');
    const plain = for (arg) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._/:=", c) == null) break false;
    } else arg.len > 0;
    if (plain) {
        try w.writeAll(arg);
    } else {
        try w.writeByte('\'');
        for (arg) |c| {
            if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
        }
        try w.writeByte('\'');
    }
}

/// Render the pipeline as a display-only shell command for approval/guard/hook
/// inspection. Never parsed or executed by a shell. Call after refusal().
pub fn forPolicy(arena: Allocator, call: tools.ToolCall) !tools.ToolCall {
    const parsed = parseCall(arena, call) orelse return error.InvalidFirePipe;
    var buf: Io.Writer.Allocating = .init(arena);
    const w = &buf.writer;
    if (parsed.glob_ext) |ext| {
        try w.writeAll("ffd");
        var it = std.mem.splitScalar(u8, ext, ',');
        while (it.next()) |seg| {
            try w.writeAll(" -e");
            try writeDisplayArg(w, seg);
        }
        try writeDisplayArg(w, parsed.dir orelse ".");
        try w.writeAll(" | ");
    }
    for (parsed.stages, 0..) |stage, i| {
        if (i > 0) try w.writeAll(" | ");
        try w.writeAll(stage.tool);
        for (stage.args) |arg| try writeDisplayArg(w, arg.string);
    }
    var input: Value = .{ .object = .empty };
    try input.object.put(arena, "command", .{ .string = buf.written() });
    return .{ .id = call.id, .name = "shell", .input = input };
}

pub fn toolBinary(a: Allocator, tool_name: []const u8) ![]const u8 {
    const filename = if (windows) try std.mem.concat(a, u8, &.{ tool_name, ".exe" }) else tool_name;
    return std.fs.path.join(a, &.{ fire.directory().?, filename });
}

fn tempBaseDir(env: ?*const std.process.Environ.Map) []const u8 {
    if (env) |m| {
        if (windows) {
            if (m.get("TEMP")) |t| if (t.len > 0) return std.mem.trimEnd(u8, t, "\\/");
            if (m.get("TMP")) |t| if (t.len > 0) return std.mem.trimEnd(u8, t, "\\/");
        } else {
            if (m.get("TMPDIR")) |t| if (t.len > 0) return std.mem.trimEnd(u8, t, "/");
        }
    }
    return if (windows) "C:\\Windows\\Temp" else "/tmp";
}

pub fn writeTempFile(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, data: []const u8) ![]const u8 {
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const name = "graff-fpipe-".* ++ std.fmt.bytesToHex(nonce, .lower) ++ ".tmp".*;
    const path = try std.fs.path.join(a, &.{ tempBaseDir(env), &name });
    const file = try Io.Dir.createFileAbsolute(io, path, .{
        .exclusive = true,
        .permissions = if (windows) .default_file else .fromMode(0o600),
    });
    errdefer Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    return path;
}

pub fn discoverFiles(gpa: Allocator, a: Allocator, io: Io, cwd: ?[]const u8, ext: []const u8, dir: []const u8) !union(enum) { files: [][]const u8, err: tools.ToolOutput } {
    const ffd_bin = try toolBinary(a, "ffd");
    var argv_list: std.ArrayList([]const u8) = .empty;
    try argv_list.append(a, ffd_bin);
    var it = std.mem.splitScalar(u8, ext, ',');
    while (it.next()) |seg| {
        try argv_list.append(a, "-e");
        try argv_list.append(a, seg);
    }
    try argv_list.append(a, ".");
    try argv_list.append(a, dir);
    var opts = jobs.toolRunOptions(cwd);
    opts.keep_tail = false;
    const run = try jobs.runCappedWithOptions(gpa, io, argv_list.items, glob_stdout_cap, tools.bash_stderr_cap, bash.subagent_deadline_ms, opts);
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    if (!jobs.ranOk(run) or run.cancelled or run.timed_out) {
        const formatted = try bash.formatCapped(gpa, "fire_pipe (ffd)", run);
        return .{ .err = .{ .text = formatted.text, .is_error = true, .cancelled = run.cancelled } };
    }
    var list: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, run.stdout, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trimEnd(u8, raw, "\r");
        if (trimmed.len == 0) continue;
        if (list.items.len >= max_glob_files) break;
        try list.append(a, try a.dupe(u8, trimmed));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.less);
    return .{ .files = list.items };
}

pub fn isFgrepNoMatch(name: []const u8, run: jobs.CappedRun) bool {
    return std.mem.eql(u8, name, "fgrep") and run.term == .exited and run.term.exited == 1 and
        !run.cancelled and !run.timed_out and run.stderr.len == 0 and !run.stderr_truncated;
}

fn finishError(ctx: tools.ToolCtx, policy: tools.ToolCall, text: []u8, cancelled: bool) tools.ToolOutput {
    const out: tools.ToolOutput = .{ .text = text, .is_error = true, .cancelled = cancelled };
    tools.runShellPostHooks(ctx, policy, out, "fire_pipe");
    return out;
}

pub fn exec(ctx: tools.ToolCtx, call: tools.ToolCall) !tools.ToolOutput {
    const gpa = ctx.gpa;
    if (refusal(call, ctx.from_sub or ctx.read_only_shell or @import("main.zig").plan_mode)) |why|
        return .{ .text = try gpa.dupe(u8, why), .is_error = true };

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const parsed = parseCall(a, call) orelse return .{ .text = try gpa.dupe(u8, invalid_msg), .is_error = true };
    const policy = try forPolicy(a, call);
    if (tools.codedbGuard(ctx, policy) orelse tools.shellHookGate(ctx, policy, "fire_pipe") orelse @import("codedbpro_report.zig").licensedGate(ctx, policy)) |blocked| return blocked;

    const glob_files: []const []const u8 = if (parsed.glob_ext) |ext| switch (try discoverFiles(gpa, a, ctx.io, ctx.agent_cwd, ext, parsed.dir orelse ".")) {
        .err => |err_out| {
            tools.runShellPostHooks(ctx, policy, err_out, "fire_pipe");
            return err_out;
        },
        .files => |files| blk: {
            if (files.len == 0) {
                const out: tools.ToolOutput = .{ .text = try gpa.dupe(u8, "No files matching extension.") };
                tools.runShellPostHooks(ctx, policy, out, "fire_pipe");
                return out;
            }
            break :blk files;
        },
    } else &.{};

    var prev_temp: ?[]const u8 = null;
    defer if (prev_temp) |p| Io.Dir.deleteFileAbsolute(ctx.io, p) catch {};

    for (parsed.stages, 0..) |stage, idx| {
        const is_last = idx + 1 == parsed.stages.len;
        const extra = if (idx == 0) glob_files.len else 0;
        const argv = try a.alloc([]const u8, 1 + stage.args.len + extra);
        argv[0] = try toolBinary(a, stage.tool);
        for (stage.args, 1..) |arg, ai| argv[ai] = arg.string;
        if (idx == 0 and glob_files.len > 0) @memcpy(argv[1 + stage.args.len ..], glob_files);

        var opts = jobs.toolRunOptions(ctx.agent_cwd);
        opts.keep_tail = is_last;
        var stdin_file: ?Io.File = null;
        defer if (stdin_file) |f| f.close(ctx.io);
        if (prev_temp) |p| {
            stdin_file = Io.Dir.openFileAbsolute(ctx.io, p, .{ .mode = .read_only }) catch |err| {
                const msg = try std.fmt.allocPrint(gpa, "fire_pipe stage {d} ({s}) failed to open intermediate input: {t}", .{ idx, stage.tool, err });
                return finishError(ctx, policy, msg, false);
            };
            opts.stdin_file = stdin_file;
        }

        const cap: usize = if (is_last) tools.bash_stdout_cap else stage_stdout_cap;
        const run = try jobs.runCappedWithOptions(gpa, ctx.io, argv, cap, tools.bash_stderr_cap, bash.subagent_deadline_ms, opts);
        defer gpa.free(run.stdout);
        defer gpa.free(run.stderr);

        if (stdin_file) |f| {
            f.close(ctx.io);
            stdin_file = null;
        }
        if (prev_temp) |p| {
            Io.Dir.deleteFileAbsolute(ctx.io, p) catch {};
            prev_temp = null;
        }

        if (is_last) {
            const out = try fire_call.formatResult(gpa, stage.tool, run);
            tools.runShellPostHooks(ctx, policy, out, "fire_pipe");
            return out;
        }

        const next_bytes: []const u8 = if (isFgrepNoMatch(stage.tool, run))
            ""
        else if (!jobs.ranOk(run) or run.cancelled or run.timed_out) {
            const detail = try bash.formatCapped(gpa, stage.tool, run);
            defer gpa.free(detail.text);
            const msg = try std.fmt.allocPrint(gpa, "fire_pipe stage {d} ({s}) failed:\n{s}", .{ idx, stage.tool, detail.text });
            return finishError(ctx, policy, msg, run.cancelled);
        } else run.stdout;

        prev_temp = writeTempFile(a, ctx.io, opts.environ_map, next_bytes) catch |err| {
            const msg = try std.fmt.allocPrint(gpa, "fire_pipe stage {d} ({s}) failed to stage output: {t}", .{ idx, stage.tool, err });
            return finishError(ctx, policy, msg, false);
        };
    }
    unreachable;
}

fn findTestFireDir(a: Allocator) ?[]const u8 {
    if (!windows) {
        if (std.c.getenv("GRAFF_TEST_FIRE_DIR")) |p| {
            const s = std.mem.span(p);
            if (s.len > 0) return s;
        }
        if (std.c.getenv("HOME")) |h| {
            const home = std.mem.span(h);
            if (home.len > 0) return std.fs.path.join(a, &.{ home, ".harness", "tools", "fire-tools" }) catch null;
        }
    }
    return null;
}

test "fire_pipe: validation, fawk restriction, read-only checks, and policy rendering" {
    const testing = std.testing;
    const prev_dir = fire.setTestDir("/tmp/test-fire");
    defer _ = fire.setTestDir(prev_dir);
    const no_local = @import("no_local_tools.zig");
    const saved_local = no_local.enabled;
    defer no_local.enabled = saved_local;
    no_local.enabled = false;

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const mk = struct {
        fn call(al: Allocator, json: []const u8) tools.ToolCall {
            return .{ .id = "p", .name = "fire_pipe", .input = std.json.parseFromSliceLeaky(Value, al, json, .{}) catch unreachable };
        }
    }.call;

    const ro_pipe = mk(a, "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-i\",\"err\",\"log.txt\"]},{\"tool\":\"fjq\",\"args\":[\"-r\",\".msg\"]}]}");
    try testing.expect(refusal(ro_pipe, true) == null);
    try testing.expect(refusal(ro_pipe, false) == null);
    try testing.expectEqual(@as(?bool, false), readOnlyArgCheck(ro_pipe));
    const rendered = try forPolicy(a, ro_pipe);
    try testing.expectEqualStrings("fgrep -i err log.txt | fjq -r .msg", rendered.input.object.get("command").?.string);

    const glob_pipe = mk(a, "{\"glob_ext\":\"jsonl\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-F\",\"err\"]},{\"tool\":\"fjq\",\"args\":[\"-s\",\"length\"]}]}");
    try testing.expect(refusal(glob_pipe, true) == null);
    try testing.expectEqual(@as(?bool, false), readOnlyArgCheck(glob_pipe));
    const glob_rendered = try forPolicy(a, glob_pipe);
    try testing.expectEqualStrings("ffd -e jsonl . | fgrep -F err | fjq -s length", glob_rendered.input.object.get("command").?.string);

    const dir_pipe = mk(a, "{\"glob_ext\":\"json\",\"dir\":\"services\",\"stages\":[{\"tool\":\"fjq\",\"args\":[\"-s\",\"length\"]}]}");
    try testing.expect(refusal(dir_pipe, true) == null);
    try testing.expectEqual(@as(?bool, false), readOnlyArgCheck(dir_pipe));
    const dir_rendered = try forPolicy(a, dir_pipe);
    try testing.expectEqualStrings("ffd -e json services | fjq -s length", dir_rendered.input.object.get("command").?.string);

    const multi_pipe = mk(a, "{\"glob_ext\":\"zig,py\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-F\",\"TODO\"]}]}");
    try testing.expect(refusal(multi_pipe, true) == null);
    const multi_rendered = try forPolicy(a, multi_pipe);
    try testing.expectEqualStrings("ffd -e zig -e py . | fgrep -F TODO", multi_rendered.input.object.get("command").?.string);

    const ext_dir_pipe = mk(a, "{\"glob_ext\":\"json\",\"dir\":\"/etc\",\"stages\":[{\"tool\":\"fjq\",\"args\":[\"-s\",\"length\"]}]}");
    try testing.expectEqual(@as(?bool, true), readOnlyArgCheck(ext_dir_pipe));

    const fawk_pipe = mk(a, "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"x\",\"a.log\"]},{\"tool\":\"fawk\",\"args\":[\"-F\",\"\\t\",\"{n++} END{print n+0}\"]}]}");
    try testing.expect(refusal(fawk_pipe, true) != null);
    try testing.expect(refusal(fawk_pipe, false) == null);
    try testing.expectEqual(@as(?bool, null), readOnlyArgCheck(fawk_pipe));

    const ext_pipe = mk(a, "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"x\",\"a.log\"]},{\"tool\":\"fjq\",\"args\":[\".\",\"/etc/hosts\"]}]}");
    try testing.expectEqual(@as(?bool, true), readOnlyArgCheck(ext_pipe));

    const fgrep_pre = mk(a, "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"--pre=sh\",\"x\",\"a\"]}]}");
    try testing.expectEqual(@as(?bool, null), readOnlyArgCheck(fgrep_pre));
    const ffd_exec = mk(a, "{\"stages\":[{\"tool\":\"ffd\",\"args\":[\"-x\",\"rm\",\".\"]}]}");
    try testing.expectEqual(@as(?bool, null), readOnlyArgCheck(ffd_exec));

    for ([_][]const u8{
        "{\"stages\":[]}",
        "{\"stages\":[{\"tool\":\"sh\",\"args\":[\"-c\",\"echo hi\"]}]}",
        "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}],\"extra\":1}",
        "{\"glob_ext\":\"-bad\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"glob_ext\":\"a/b\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"glob_ext\":\"\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"glob_ext\":\"zig,\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"glob_ext\":\",py\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"glob_ext\":\"a,,b\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"glob_ext\":\"-x,y\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"glob_ext\":\"a,b,c,d,e,f,g,h,i\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"dir\":\"services\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
        "{\"glob_ext\":\"json\",\"dir\":\"-bad\",\"stages\":[{\"tool\":\"fjq\",\"args\":[\"-s\",\"length\"]}]}",
        "{\"glob_ext\":\"json\",\"stages\":[{\"tool\":\"ffd\",\"args\":[\"-g\",\"*.json\"]},{\"tool\":\"fjq\",\"args\":[\"-s\",\"length\"]}]}",
        "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\\nb\"]}]}",
        "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"],\"extra\":true}]}",
        "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"a\"]},{\"tool\":\"fgrep\",\"args\":[\"a\"]},{\"tool\":\"fgrep\",\"args\":[\"a\"]},{\"tool\":\"fgrep\",\"args\":[\"a\"]},{\"tool\":\"fgrep\",\"args\":[\"a\"]},{\"tool\":\"fgrep\",\"args\":[\"a\"]},{\"tool\":\"fgrep\",\"args\":[\"a\"]},{\"tool\":\"fgrep\",\"args\":[\"a\"]},{\"tool\":\"fgrep\",\"args\":[\"a\"]}]}",
    }) |bad| try testing.expect(refusal(mk(a, bad), false) != null);
}

test "fire_pipe: live glob_ext pipeline, fgrep rc=1 passthrough, and rlm dispatch" {
    if (windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = findTestFireDir(a) orelse return error.SkipZigTest;
    const fgrep_path = try std.fs.path.join(a, &.{ dir, "fgrep" });
    Io.Dir.accessAbsolute(io, fgrep_path, .{}) catch return error.SkipZigTest;

    const prev_dir = fire.setTestDir(dir);
    defer _ = fire.setTestDir(prev_dir);

    var f = try @import("rlm_order_tests.zig").Fixture.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(io, .{ .sub_path = "a.jsonl", .data = "{\"env\":\"prod\",\"cost\":10}\n{\"env\":\"dev\",\"cost\":99}\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "b.jsonl", .data = "{\"env\":\"prod\",\"cost\":25}\n" });
    try f.tmp.dir.createDir(io, "sub", .default_dir);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "sub/c.jsonl", .data = "{\"env\":\"prod\",\"cost\":7}\n" });

    const ctx = f.ctx();
    const sum_call: tools.ToolCall = .{
        .id = "s1",
        .name = "fire_pipe",
        .input = try std.json.parseFromSliceLeaky(Value, a, "{\"glob_ext\":\"jsonl\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-h\",\"\\\"prod\\\"\"]},{\"tool\":\"fjq\",\"args\":[\"-s\",\"map(.cost) | add\"]}]}", .{}),
    };
    const sum_out = try exec(ctx, sum_call);
    defer gpa.free(sum_out.text);
    try testing.expect(!sum_out.is_error);
    try testing.expectEqualStrings("42", std.mem.trim(u8, sum_out.text, " \r\n"));

    const sub_call: tools.ToolCall = .{
        .id = "s1b",
        .name = "fire_pipe",
        .input = try std.json.parseFromSliceLeaky(Value, a, "{\"glob_ext\":\"jsonl\",\"dir\":\"sub\",\"stages\":[{\"tool\":\"fjq\",\"args\":[\"-s\",\"map(.cost) | add\"]}]}", .{}),
    };
    const sub_out = try exec(ctx, sub_call);
    defer gpa.free(sub_out.text);
    try testing.expect(!sub_out.is_error);
    try testing.expectEqualStrings("7", std.mem.trim(u8, sub_out.text, " \r\n"));

    const nomatch_call: tools.ToolCall = .{
        .id = "s2",
        .name = "fire_pipe",
        .input = try std.json.parseFromSliceLeaky(Value, a, "{\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-F\",\"NO_SUCH_TOKEN\",\"a.jsonl\"]},{\"tool\":\"fawk\",\"args\":[\"END{print n+0}\"]}]}", .{}),
    };
    const nomatch_out = try exec(ctx, nomatch_call);
    defer gpa.free(nomatch_out.text);
    try testing.expect(!nomatch_out.is_error);
    try testing.expectEqualStrings("0", std.mem.trim(u8, nomatch_out.text, " \r\n"));

    const rlm_out = try f.run("r = fire_pipe({\"glob_ext\":\"jsonl\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-h\",\"\\\"prod\\\"\"]},{\"tool\":\"fjq\",\"args\":[\"-s\",\"length\"]}]})\nprint(r)");
    defer gpa.free(rlm_out.text);
    try testing.expect(!rlm_out.is_error);
    try testing.expectEqualStrings("3", std.mem.trim(u8, rlm_out.text, " \r\n"));

    try f.tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const hit = 1;\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "b.py", .data = "hit = 2\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "c.md", .data = "hit in docs\n" });
    const multi_call: tools.ToolCall = .{
        .id = "s3",
        .name = "fire_pipe",
        .input = try std.json.parseFromSliceLeaky(Value, a, "{\"glob_ext\":\"zig,py\",\"stages\":[{\"tool\":\"fgrep\",\"args\":[\"-H\",\"-F\",\"hit\"]}]}", .{}),
    };
    const multi_out = try exec(ctx, multi_call);
    defer gpa.free(multi_out.text);
    try testing.expect(!multi_out.is_error);
    try testing.expect(std.mem.indexOf(u8, multi_out.text, "a.zig") != null);
    try testing.expect(std.mem.indexOf(u8, multi_out.text, "b.py") != null);
    try testing.expect(std.mem.indexOf(u8, multi_out.text, "c.md") == null);
}
