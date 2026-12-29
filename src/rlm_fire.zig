//! Native Fire tools (fgrep, ffd, fdu, fjq, fawk) as first-class off-context
//! builtins inside `rlm`. Bound variable names passed as arg 0 (or input=name)
//! pipe on stdin through private 0o600 temp files with zero shell parsing.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const tools = @import("tools.zig");
const fire_call = @import("fire_call.zig");
const fire_pipe = @import("fire_pipe.zig");
const jobs = @import("jobs.zig");
const bash = @import("exec_bash.zig");
const spec_ptc = @import("spec_ptc.zig");
const rlm_spec = @import("rlm_spec.zig");

pub const StmtHit = union(enum) { miss, ok, fail: tools.ToolOutput };
const bind_stdout_cap: usize = 8 * 1024 * 1024;

const ParsedCall = struct {
    assign: ?[]const u8,
    tool: []const u8,
    args: []const []const u8,
    stdin_data: ?[]const u8,
    glob_ext: ?[]const u8,
    dir: ?[]const u8,
};

fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    const c0 = s[0];
    if (!std.ascii.isAlphabetic(c0) and c0 != '_') return false;
    for (s[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn findBind(binds: []const rlm_spec.Binding, name: []const u8) ?[]const u8 {
    var i = binds.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, binds[i].name, name)) return binds[i].text;
    }
    return null;
}

fn unquoteString(a: Allocator, raw: []const u8) !?[]const u8 {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len < 2 or (t[0] != '"' and t[0] != '\'') or t[t.len - 1] != t[0]) return null;
    const q = t[0];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i + 1 < t.len) : (i += 1) {
        const c = t[i];
        if (c == '\\' and i + 2 < t.len) {
            i += 1;
            const esc = t[i];
            switch (esc) {
                'n' => try out.append(a, '\n'),
                'r' => try out.append(a, '\r'),
                't' => try out.append(a, '\t'),
                '\\' => try out.append(a, '\\'),
                '"' => try out.append(a, '"'),
                '\'' => try out.append(a, '\''),
                else => {
                    try out.append(a, '\\');
                    try out.append(a, esc);
                },
            }
        } else if (c == q) {
            return null;
        } else {
            try out.append(a, c);
        }
    }
    return try out.toOwnedSlice(a);
}

fn splitKw(raw: []const u8) ?struct { key: []const u8, val: []const u8 } {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len == 0 or t[0] == '"' or t[0] == '\'') return null;
    const eq = std.mem.indexOfScalar(u8, t, '=') orelse return null;
    if (eq + 1 < t.len and t[eq + 1] == '=') return null;
    const key = std.mem.trim(u8, t[0..eq], " \t");
    if (!isIdent(key)) return null;
    return .{ .key = key, .val = std.mem.trim(u8, t[eq + 1 ..], " \t") };
}

fn failOut(gpa: Allocator, text: []const u8) StmtHit {
    return .{ .fail = .{ .text = gpa.dupe(u8, text) catch &.{}, .is_error = true } };
}

fn failOwned(text: []u8) StmtHit {
    return .{ .fail = .{ .text = text, .is_error = true } };
}

fn parseFireStmt(a: Allocator, gpa: Allocator, stmt: []const u8, binds: []const rlm_spec.Binding) !union(enum) { miss, ok: ParsedCall, fail: StmtHit } {
    const trimmed = std.mem.trim(u8, spec_ptc.stripComment(stmt), " \t");
    if (trimmed.len == 0) return .miss;
    var assign: ?[]const u8 = null;
    var expr = trimmed;
    const first_paren = std.mem.indexOfScalar(u8, trimmed, '(') orelse return .miss;
    if (std.mem.indexOfScalar(u8, trimmed[0..first_paren], '=')) |eq| {
        if (eq + 1 < trimmed.len and trimmed[eq + 1] == '=') return .miss;
        const lhs = std.mem.trim(u8, trimmed[0..eq], " \t");
        if (!isIdent(lhs)) return .miss;
        assign = lhs;
        expr = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
    }
    const open = std.mem.indexOfScalar(u8, expr, '(') orelse return .miss;
    if (expr[expr.len - 1] != ')') return .miss;
    const name = std.mem.trim(u8, expr[0..open], " \t");
    if (!fire_pipe.isFireToolName(name)) return .miss;
    const inner = expr[open + 1 .. expr.len - 1];
    const parts = spec_ptc.splitTopLevel(a, inner, ',') catch return .{ .fail = failOut(gpa, "rlm: malformed Fire tool arguments") };

    var argv_list: std.ArrayList([]const u8) = .empty;
    var stdin_data: ?[]const u8 = null;
    var glob_ext: ?[]const u8 = null;
    var dir: ?[]const u8 = null;
    var seen_pos: usize = 0;

    for (parts) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) continue;
        if (splitKw(part)) |kw| {
            if (std.mem.eql(u8, kw.key, "glob_ext")) {
                const s = (try unquoteString(a, kw.val)) orelse return .{ .fail = failOut(gpa, "rlm: glob_ext must be a quoted string") };
                if (!fire_pipe.isValidGlobExt(s)) return .{ .fail = failOut(gpa, "rlm: invalid glob_ext (1-8 comma-separated [A-Za-z0-9._-] exts, max 64 chars)") };
                glob_ext = s;
            } else if (std.mem.eql(u8, kw.key, "dir")) {
                const s = (try unquoteString(a, kw.val)) orelse return .{ .fail = failOut(gpa, "rlm: dir must be a quoted string") };
                if (!fire_pipe.isValidDir(s)) return .{ .fail = failOut(gpa, "rlm: invalid dir (max 512 chars, no leading '-' or control chars)") };
                dir = s;
            } else if (std.mem.eql(u8, kw.key, "input")) {
                if (stdin_data != null) return .{ .fail = failOut(gpa, "rlm: duplicate stdin input binding") };
                if (!isIdent(kw.val)) return .{ .fail = failOut(gpa, "rlm: input= must name a bound variable") };
                stdin_data = findBind(binds, kw.val) orelse {
                    const msg = try std.fmt.allocPrint(gpa, "rlm: unbound variable '{s}' passed to {s}(input=...)", .{ kw.val, name });
                    return .{ .fail = failOwned(msg) };
                };
            } else {
                const msg = try std.fmt.allocPrint(gpa, "rlm: unknown keyword '{s}' for {s}() (supported: input, glob_ext, dir)", .{ kw.key, name });
                return .{ .fail = failOwned(msg) };
            }
            continue;
        }
        if (try unquoteString(a, part)) |s| {
            for (s) |c| if (std.ascii.isControl(c) and c != '\t') return .{ .fail = failOut(gpa, "rlm: Fire tool args cannot contain control characters other than tab") };
            try argv_list.append(a, s);
            seen_pos += 1;
            continue;
        }
        if (seen_pos == 0 and stdin_data == null and isIdent(part)) {
            stdin_data = findBind(binds, part) orelse {
                const msg = try std.fmt.allocPrint(gpa, "rlm: unbound variable '{s}' passed to {s}(); bind it first or quote it as a string", .{ part, name });
                return .{ .fail = failOwned(msg) };
            };
            seen_pos += 1;
            continue;
        }
        const msg = try std.fmt.allocPrint(gpa, "rlm: invalid argument '{s}' for {s}(); pass quoted strings (or a bound variable name first to pipe on stdin)", .{ part, name });
        return .{ .fail = failOwned(msg) };
    }

    if (argv_list.items.len == 0 and !(std.mem.eql(u8, name, "ffd") and dir != null))
        return .{ .fail = failOut(gpa, "rlm: Fire tool requires 1-128 string arguments") };
    if (argv_list.items.len > fire_pipe.max_args)
        return .{ .fail = failOut(gpa, "rlm: Fire tool requires 1-128 string arguments") };
    if (dir != null and glob_ext == null and !std.mem.eql(u8, name, "ffd"))
        return .{ .fail = failOut(gpa, "rlm: dir= requires glob_ext=") };
    if (glob_ext != null and std.mem.eql(u8, name, "ffd"))
        return .{ .fail = failOut(gpa, "rlm: do not pass glob_ext= to ffd(); glob_ext already runs ffd") };
    if (glob_ext != null and stdin_data != null)
        return .{ .fail = failOut(gpa, "rlm: cannot combine stdin bind with glob_ext=") };

    return .{ .ok = .{
        .assign = assign,
        .tool = name,
        .args = argv_list.items,
        .stdin_data = stdin_data,
        .glob_ext = glob_ext,
        .dir = dir,
    } };
}

fn ffdValueFlag(flag: []const u8) bool {
    const flags = [_][]const u8{ "-e", "--extension", "-t", "--type", "-d", "--max-depth", "--min-depth", "--exact-depth", "-E", "--exclude", "-S", "--size", "-C", "--base-directory", "-j", "--threads", "--max-results", "--and", "--changed-within", "--changed-before", "--ignore-file", "--ignore-contain", "--path-separator", "--search-path" };
    for (flags) |f| if (std.mem.eql(u8, flag, f)) return true;
    return false;
}

fn hasGlobMeta(s: []const u8) bool {
    for (s) |c| {
        if (c == '*' or c == '?' or c == '[' or c == '{') return true;
    }
    return false;
}

fn normalizeFfdArgs(a: Allocator, raw_args: []const []const u8, explicit_dir: ?[]const u8) ![]const []const u8 {
    const args = try a.dupe([]const u8, raw_args);
    var has_full_path = false;
    var past_dash_dash = false;
    for (args) |arg| {
        if (!past_dash_dash and std.mem.eql(u8, arg, "--")) {
            past_dash_dash = true;
            continue;
        }
        if (!past_dash_dash and (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--full-path"))) {
            has_full_path = true;
        }
    }

    var has_pattern = false;
    var has_path = false;
    var saw_glob = false;
    var split_idx: ?usize = null;
    var split_tail: []const u8 = "";
    var split_dir: []const u8 = "";
    past_dash_dash = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!past_dash_dash and std.mem.eql(u8, arg, "--")) {
            past_dash_dash = true;
            continue;
        }
        if (!past_dash_dash and ffdValueFlag(arg)) {
            if (i + 1 < args.len) i += 1;
            continue;
        }
        if (!past_dash_dash and (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--glob"))) {
            saw_glob = true;
            continue;
        }
        if (!past_dash_dash and arg.len > 1 and arg[0] == '-') continue;
        if (!has_pattern) {
            has_pattern = true;
            if (saw_glob and explicit_dir == null and !has_full_path) {
                if (std.mem.lastIndexOfScalar(u8, arg, '/')) |slash| {
                    const prefix = arg[0..slash];
                    const tail = arg[slash + 1 ..];
                    if (prefix.len > 0 and tail.len > 0 and !hasGlobMeta(prefix) and fire_pipe.isValidDir(prefix)) {
                        split_idx = i;
                        split_tail = tail;
                        split_dir = prefix;
                    }
                }
            }
            saw_glob = false;
        } else {
            has_path = true;
        }
    }

    var dir = explicit_dir;
    if (dir == null and !has_path) {
        if (split_idx) |idx| {
            args[idx] = split_tail;
            dir = split_dir;
        }
    }
    if (dir) |d| {
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, args);
        if (!has_pattern) try out.append(a, ".");
        try out.append(a, d);
        return try out.toOwnedSlice(a);
    }
    return args;
}

fn errorHint(tool: []const u8) []const u8 {
    if (std.mem.eql(u8, tool, "fgrep")) return "\nHint: fgrep([bind,] \"-E|-F|-i|-n|-c|-h\", \"pat\"[, \"file\"] | glob_ext=\"a,b\", dir=\"sub\"); flags before pattern before files; use -E for regex.";
    if (std.mem.eql(u8, tool, "ffd")) return "\nHint: ffd(\"-e\", \"ext\", \"dir\") or ffd(\"-g\", \"*.ext\", \"dir\"); no -name; use dir=\"sub\" or pass dir last.";
    if (std.mem.eql(u8, tool, "fjq")) return "\nHint: fjq([bind,] \"-r|-s\", \"filter\"[, \"file\"] | glob_ext=\"json\", dir=\"sub\"); filter before file.";
    if (std.mem.eql(u8, tool, "fawk")) return "\nHint: fawk([bind,] \"-F\", \"sep\", \"prog\"[, \"file\"] | glob_ext=\"csv|log\", dir=\"sub\").";
    if (std.mem.eql(u8, tool, "fdu")) return "\nHint: fdu(\"-s\", \"dir\").";
    return "";
}

fn buildGateCall(a: Allocator, parsed: ParsedCall) !tools.ToolCall {
    var args_arr = std.json.Array.init(a);
    for (parsed.args) |arg| try args_arr.append(.{ .string = arg });
    if (parsed.glob_ext) |ext| {
        var stage_obj: std.json.ObjectMap = .empty;
        try stage_obj.put(a, "tool", .{ .string = parsed.tool });
        try stage_obj.put(a, "args", .{ .array = args_arr });
        var stages_arr = std.json.Array.init(a);
        try stages_arr.append(.{ .object = stage_obj });
        var root_obj: std.json.ObjectMap = .empty;
        try root_obj.put(a, "stages", .{ .array = stages_arr });
        try root_obj.put(a, "glob_ext", .{ .string = ext });
        if (parsed.dir) |d| try root_obj.put(a, "dir", .{ .string = d });
        return .{ .id = "rlm", .name = "fire_pipe", .input = .{ .object = root_obj } };
    }
    var root_obj: std.json.ObjectMap = .empty;
    try root_obj.put(a, "args", .{ .array = args_arr });
    return .{ .id = "rlm", .name = parsed.tool, .input = .{ .object = root_obj } };
}

fn finishText(ctx: tools.ToolCtx, assign: ?[]const u8, arena: Allocator, bind_out: ?*std.ArrayList(rlm_spec.Binding), printed: *std.ArrayList(u8), add_newline: bool, text: []const u8) !void {
    if (assign) |nm| {
        try bind_out.?.append(arena, .{ .name = try arena.dupe(u8, nm), .text = try arena.dupe(u8, text) });
    } else {
        if (add_newline and printed.items.len > 0) try printed.append(ctx.gpa, '\n');
        try printed.appendSlice(ctx.gpa, text);
    }
}

pub fn evalExpr(
    ctx: tools.ToolCtx,
    arena: Allocator,
    expr: []const u8,
    binds: []const rlm_spec.Binding,
    out_text: *std.ArrayList(u8),
) !StmtHit {
    const parsed_raw = switch (try parseFireStmt(arena, ctx.gpa, expr, binds)) {
        .miss => return .miss,
        .fail => |f| return f,
        .ok => |p| p,
    };
    if (parsed_raw.assign != null) return .miss;
    var parsed = parsed_raw;
    if (std.mem.eql(u8, parsed.tool, "ffd")) {
        parsed.args = try normalizeFfdArgs(arena, parsed.args, parsed.dir);
        parsed.dir = null;
    }
    return execParsed(ctx, arena, parsed, null, out_text, false);
}

pub fn evalStmt(
    ctx: tools.ToolCtx,
    arena: Allocator,
    stmt: []const u8,
    binds: []const rlm_spec.Binding,
    bind_out: *std.ArrayList(rlm_spec.Binding),
    printed: *std.ArrayList(u8),
) !StmtHit {
    var parsed = switch (try parseFireStmt(arena, ctx.gpa, stmt, binds)) {
        .miss => return .miss,
        .fail => |f| return f,
        .ok => |p| p,
    };
    if (std.mem.eql(u8, parsed.tool, "ffd")) {
        parsed.args = try normalizeFfdArgs(arena, parsed.args, parsed.dir);
        parsed.dir = null;
    }
    return execParsed(ctx, arena, parsed, bind_out, printed, true);
}

fn execParsed(
    ctx: tools.ToolCtx,
    arena: Allocator,
    parsed: ParsedCall,
    bind_out: ?*std.ArrayList(rlm_spec.Binding),
    printed: *std.ArrayList(u8),
    add_newline: bool,
) !StmtHit {
    if (!fire_call.available()) return failOut(ctx.gpa, "rlm: Fire tools require an enabled, verified bundle.");
    if (ctx.from_sub and !@import("worker_policy.zig").allows(parsed.tool))
        return failOut(ctx.gpa, "worker batch supports only native file, shell, and read-only Fire calls");
    if (@import("hard_policy_gate.zig").exec(ctx, .{ .id = "rlm", .name = parsed.tool, .input = .null })) |blocked|
        return .{ .fail = blocked };

    const gate_call = try buildGateCall(arena, parsed);
    if (fire_call.refusal(gate_call, ctx.from_sub or ctx.read_only_shell or @import("main.zig").plan_mode)) |why|
        return failOut(ctx.gpa, why);
    if (ctx.host_gate) |gate| {
        const gated: tools.ToolCall = .{ .id = gate.call_id, .name = gate_call.name, .input = gate_call.input };
        if (gate.check(gate.context, gated)) |denied| return .{ .fail = denied };
    }
    const policy = try fire_call.forPolicy(arena, gate_call);
    if (tools.codedbGuard(ctx, policy) orelse tools.shellHookGate(ctx, policy, parsed.tool) orelse @import("codedbpro_report.zig").licensedGate(ctx, policy)) |blocked|
        return .{ .fail = blocked };

    const glob_files: []const []const u8 = if (parsed.glob_ext) |ext| switch (try fire_pipe.discoverFiles(ctx.gpa, arena, ctx.io, ctx.agent_cwd, ext, parsed.dir orelse ".")) {
        .err => |err_out| {
            tools.runShellPostHooks(ctx, policy, err_out, parsed.tool);
            return .{ .fail = err_out };
        },
        .files => |files| blk: {
            if (files.len == 0) {
                const msg = try arena.dupe(u8, if (parsed.assign != null) "" else "No files matching extension.");
                tools.runShellPostHooks(ctx, policy, .{ .text = msg }, parsed.tool);
                try finishText(ctx, parsed.assign, arena, bind_out, printed, add_newline, msg);
                return .ok;
            }
            break :blk files;
        },
    } else &.{};

    const argv = try arena.alloc([]const u8, 1 + parsed.args.len + glob_files.len);
    argv[0] = try fire_pipe.toolBinary(arena, parsed.tool);
    @memcpy(argv[1 .. 1 + parsed.args.len], parsed.args);
    if (glob_files.len > 0) @memcpy(argv[1 + parsed.args.len ..], glob_files);

    var opts = jobs.toolRunOptions(ctx.agent_cwd);
    opts.keep_tail = parsed.assign == null;
    var temp_path: ?[]const u8 = null;
    defer if (temp_path) |p| Io.Dir.deleteFileAbsolute(ctx.io, p) catch {};
    var stdin_file: ?Io.File = null;
    defer if (stdin_file) |f| f.close(ctx.io);
    if (parsed.stdin_data) |data| {
        const p = fire_pipe.writeTempFile(arena, ctx.io, opts.environ_map, data) catch |err| {
            const msg = try std.fmt.allocPrint(ctx.gpa, "rlm: {s} failed to stage stdin: {t}", .{ parsed.tool, err });
            return .{ .fail = .{ .text = msg, .is_error = true } };
        };
        temp_path = p;
        stdin_file = Io.Dir.openFileAbsolute(ctx.io, p, .{ .mode = .read_only }) catch |err| {
            const msg = try std.fmt.allocPrint(ctx.gpa, "rlm: {s} failed to open staged stdin: {t}", .{ parsed.tool, err });
            return .{ .fail = .{ .text = msg, .is_error = true } };
        };
        opts.stdin_file = stdin_file;
    }

    const cap: usize = if (parsed.assign != null) bind_stdout_cap else tools.bash_stdout_cap;
    const run = try jobs.runCappedWithOptions(ctx.gpa, ctx.io, argv, cap, tools.bash_stderr_cap, bash.subagent_deadline_ms, opts);
    defer ctx.gpa.free(run.stdout);
    defer ctx.gpa.free(run.stderr);

    if (parsed.assign != null and fire_pipe.isFgrepNoMatch(parsed.tool, run)) {
        tools.runShellPostHooks(ctx, policy, .{ .text = &.{} }, parsed.tool);
        try finishText(ctx, parsed.assign, arena, bind_out, printed, add_newline, "");
        return .ok;
    }
    const out = try fire_call.formatResult(ctx.gpa, parsed.tool, run);
    defer ctx.gpa.free(out.text);
    tools.runShellPostHooks(ctx, policy, out, parsed.tool);
    if (out.is_error or out.cancelled) {
        const hint = if (out.is_error and !out.cancelled) errorHint(parsed.tool) else "";
        return .{ .fail = .{ .text = try std.mem.concat(ctx.gpa, u8, &.{ out.text, hint }), .is_error = out.is_error, .cancelled = out.cancelled } };
    }
    try finishText(ctx, parsed.assign, arena, bind_out, printed, add_newline, out.text);
    return .ok;
}

fn findTestFireDir(a: Allocator) ?[]const u8 {
    if (@import("builtin").os.tag == .windows) return null;
    if (std.c.getenv("GRAFF_TEST_FIRE_DIR")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return s;
    }
    if (std.c.getenv("HOME")) |h| {
        const home = std.mem.span(h);
        if (home.len > 0) return std.fs.path.join(a, &.{ home, ".harness", "tools", "fire-tools" }) catch null;
    }
    return null;
}

test "rlm_fire: validation, restricted fawk refusal, and unavailable bundle" {
    const testing = std.testing;
    const fire = @import("fire_tools.zig");
    var f = try @import("rlm_order_tests.zig").Fixture.init();
    defer f.deinit();
    const gpa = testing.allocator;

    const prev_off = fire.setTestDir(null);
    defer _ = fire.setTestDir(prev_off);
    const unavail = try f.run("fgrep(\"x\", \"target.txt\")");
    defer gpa.free(unavail.text);
    try testing.expect(unavail.is_error);
    try testing.expect(std.mem.indexOf(u8, unavail.text, "verified bundle") != null);

    _ = fire.setTestDir("/tmp/test-fire");
    var sub_ctx = f.ctx();
    sub_ctx.read_only_shell = true;
    const blocked = try @import("rlm.zig").runScript(sub_ctx, "x = fawk(\"{print}\", \"target.txt\")");
    defer gpa.free(blocked.text);
    try testing.expect(blocked.is_error);

    for ([_][]const u8{
        "x = ffd(\"-g\", \"*.json\", glob_ext=\"json\")",
        "x = fgrep(\"a\", dir=\"sub\")",
        "r = \"abc\"\nx = fgrep(r, \"a\", glob_ext=\"txt\")",
        "x = fgrep(missing_var, \"a\")",
    }) |bad| {
        const out = try f.run(bad);
        defer gpa.free(out.text);
        try testing.expect(out.is_error);
    }
}

test "rlm_fire: live bound-variable stdin piping, glob_ext+dir, and rc=1 empty passthrough" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const fire = @import("fire_tools.zig");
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
    try f.tmp.dir.writeFile(io, .{ .sub_path = "rows.tsv", .data = "prod\t15\ndev\t8\nprod\t27\n" });

    const r1 = try f.run("rows = fgrep(\"-h\", \"\\\"prod\\\"\", glob_ext=\"jsonl\")\ntot = fjq(rows, \"-s\", \"map(.cost) | add\")\nprint(tot)");
    defer gpa.free(r1.text);
    try testing.expect(!r1.is_error);
    try testing.expectEqualStrings("42", std.mem.trim(u8, r1.text, " \r\n"));

    const r2 = try f.run("doc = read_file(\"rows.tsv\")\nhits = fgrep(doc, \"-i\", \"prod\")\ns = fawk(hits, \"-F\", \"\\t\", \"{n+=$2} END{print n}\")\nprint(s)");
    defer gpa.free(r2.text);
    try testing.expect(!r2.is_error);
    try testing.expectEqualStrings("42", std.mem.trim(u8, r2.text, " \r\n"));

    const r3 = try f.run("s3 = fjq(\"-s\", \"map(.cost) | add\", glob_ext=\"jsonl\", dir=\"sub\")\nprint(s3)");
    defer gpa.free(r3.text);
    try testing.expect(!r3.is_error);
    try testing.expectEqualStrings("7", std.mem.trim(u8, r3.text, " \r\n"));

    const r4 = try f.run("r = fgrep(\"-F\", \"NO_SUCH_TOKEN\", \"a.jsonl\")\nz = fawk(r, \"END{print n+0}\")\nprint(z)");
    defer gpa.free(r4.text);
    try testing.expect(!r4.is_error);
    try testing.expectEqualStrings("0", std.mem.trim(u8, r4.text, " \r\n"));

    try f.tmp.dir.writeFile(io, .{ .sub_path = "m.zig", .data = "const needle = 1;\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "m.py", .data = "needle = 2\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "m.md", .data = "needle docs\n" });
    const r5 = try f.run("hits = fgrep(\"-H\", \"-F\", \"needle\", glob_ext=\"zig,py\")\nprint(hits)");
    defer gpa.free(r5.text);
    try testing.expect(!r5.is_error);
    try testing.expect(std.mem.indexOf(u8, r5.text, "m.zig") != null);
    try testing.expect(std.mem.indexOf(u8, r5.text, "m.py") != null);
    try testing.expect(std.mem.indexOf(u8, r5.text, "m.md") == null);

    const r6 = try f.run("files = ffd(\"-e\", \"jsonl\")\nn = len(files)\nprint(n)");
    defer gpa.free(r6.text);
    try testing.expect(!r6.is_error);
    try testing.expectEqualStrings("3", std.mem.trim(u8, r6.text, " \r\n"));

    const r7 = try f.run("print(ffd(\"-e\", \"jsonl\"))");
    defer gpa.free(r7.text);
    try testing.expect(!r7.is_error);
    try testing.expect(std.mem.indexOf(u8, r7.text, "a.jsonl") != null);
    try testing.expect(std.mem.indexOf(u8, r7.text, "sub/c.jsonl") != null);

    for ([_][]const u8{
        "ffd(\".\", dir=\"sub\")",
        "ffd(\"-e\", \"jsonl\", dir=\"sub\")",
        "ffd(dir=\"sub\")",
        "ffd(\"-g\", \"sub/*.jsonl\")",
    }) |stmt| {
        const rx = try f.run(stmt);
        defer gpa.free(rx.text);
        try testing.expect(!rx.is_error);
        try testing.expect(std.mem.indexOf(u8, rx.text, "sub/c.jsonl") != null);
        try testing.expect(std.mem.indexOf(u8, rx.text, "Hint:") == null);
    }

    const r_ext = try parseFireStmt(a, gpa, "ffd(\"-g\", \"/etc/*.conf\")", &.{});
    try testing.expect(r_ext == .ok);
    var p_ext = r_ext.ok;
    p_ext.args = try normalizeFfdArgs(a, p_ext.args, p_ext.dir);
    p_ext.dir = null;
    try testing.expectEqual(@as(?bool, true), fire_call.readOnlyArgCheck(try buildGateCall(a, p_ext)));

    const r_ext_dir = try parseFireStmt(a, gpa, "ffd(dir=\"/etc\")", &.{});
    try testing.expect(r_ext_dir == .ok);
    var p_ext_dir = r_ext_dir.ok;
    p_ext_dir.args = try normalizeFfdArgs(a, p_ext_dir.args, p_ext_dir.dir);
    p_ext_dir.dir = null;
    try testing.expectEqual(@as(?bool, true), fire_call.readOnlyArgCheck(try buildGateCall(a, p_ext_dir)));

    const r_err_fgrep = try f.run("fgrep(\"a.jsonl\", \"-n\", \"prod\")");
    defer gpa.free(r_err_fgrep.text);
    try testing.expect(r_err_fgrep.is_error);
    try testing.expect(std.mem.indexOf(u8, r_err_fgrep.text, "Hint: fgrep(") != null);

    const r_err_fjq = try f.run("fjq(\"services\", \"-r\", \".name\")");
    defer gpa.free(r_err_fjq.text);
    try testing.expect(r_err_fjq.is_error);
    try testing.expect(std.mem.indexOf(u8, r_err_fjq.text, "Hint: fjq(") != null);

    const r_assign_print = try f.run("print(x = ffd(\"-e\", \"jsonl\"))");
    defer gpa.free(r_assign_print.text);
    try testing.expect(r_assign_print.is_error);
}
