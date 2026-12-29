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

    if (argv_list.items.len == 0 or argv_list.items.len > fire_pipe.max_args)
        return .{ .fail = failOut(gpa, "rlm: Fire tool requires 1-128 string arguments") };
    if (dir != null and glob_ext == null)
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

fn finishText(ctx: tools.ToolCtx, assign: ?[]const u8, arena: Allocator, bind_out: *std.ArrayList(rlm_spec.Binding), printed: *std.ArrayList(u8), text: []const u8) !void {
    if (assign) |nm| {
        try bind_out.append(arena, .{ .name = try arena.dupe(u8, nm), .text = try arena.dupe(u8, text) });
    } else {
        if (printed.items.len > 0) try printed.append(ctx.gpa, '\n');
        try printed.appendSlice(ctx.gpa, text);
    }
}

pub fn evalStmt(
    ctx: tools.ToolCtx,
    arena: Allocator,
    stmt: []const u8,
    binds: []const rlm_spec.Binding,
    bind_out: *std.ArrayList(rlm_spec.Binding),
    printed: *std.ArrayList(u8),
) !StmtHit {
    const parsed = switch (try parseFireStmt(arena, ctx.gpa, stmt, binds)) {
        .miss => return .miss,
        .fail => |f| return f,
        .ok => |p| p,
    };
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
                try finishText(ctx, parsed.assign, arena, bind_out, printed, msg);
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
        try finishText(ctx, parsed.assign, arena, bind_out, printed, "");
        return .ok;
    }
    const out = try fire_call.formatResult(ctx.gpa, parsed.tool, run);
    defer ctx.gpa.free(out.text);
    tools.runShellPostHooks(ctx, policy, out, parsed.tool);
    if (out.is_error or out.cancelled) {
        return .{ .fail = .{ .text = try ctx.gpa.dupe(u8, out.text), .is_error = out.is_error, .cancelled = out.cancelled } };
    }
    try finishText(ctx, parsed.assign, arena, bind_out, printed, out.text);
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
}
