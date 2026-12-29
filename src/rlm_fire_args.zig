//! Argument normalization and recovery hints for Fire builtins inside `rlm`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fire_pipe = @import("fire_pipe.zig");

const fgrep_recurse_flags = [_][]const u8{
    "-r",
    "--exclude-dir=.git",
    "--exclude-dir=.graff",
    "--exclude-dir=node_modules",
    "--exclude-dir=.zig-cache",
    "--exclude-dir=__pycache__",
};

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

pub fn normalizeFfdArgs(a: Allocator, raw_args: []const []const u8, explicit_dir: ?[]const u8) ![]const []const u8 {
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

fn fgrepLongValueFlag(flag: []const u8) bool {
    const flags = [_][]const u8{
        "--regexp",      "--file",        "--max-count",    "--after-context", "--before-context",
        "--context",     "--directories", "--devices",      "--exclude",       "--exclude-from",
        "--exclude-dir", "--include",     "--binary-files", "--label",         "--color",
        "--colour",
    };
    for (flags) |f| if (std.mem.eql(u8, flag, f)) return true;
    return false;
}

fn prependRecurse(a: Allocator, raw_args: []const []const u8, append_dot: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &fgrep_recurse_flags);
    try out.appendSlice(a, raw_args);
    if (append_dot) try out.append(a, ".");
    return try out.toOwnedSlice(a);
}

pub fn normalizeFgrepArgs(
    a: Allocator,
    io: Io,
    cwd: ?[]const u8,
    raw_args: []const []const u8,
    has_stdin: bool,
    has_glob_ext: bool,
) ![]const []const u8 {
    if (has_stdin or has_glob_ext) return raw_args;
    var has_explicit_pat = false;
    var has_recursive = false;
    var pos_list: std.ArrayList([]const u8) = .empty;
    var past_dash_dash = false;
    var i: usize = 0;
    while (i < raw_args.len) : (i += 1) {
        const arg = raw_args[i];
        if (!past_dash_dash and std.mem.eql(u8, arg, "--")) {
            past_dash_dash = true;
            continue;
        }
        if (!past_dash_dash and std.mem.startsWith(u8, arg, "--")) {
            const name = std.mem.sliceTo(arg, '=');
            const has_eq = std.mem.indexOfScalar(u8, arg, '=') != null;
            if (std.mem.eql(u8, name, "--regexp") or std.mem.eql(u8, name, "--file")) has_explicit_pat = true;
            if (std.mem.eql(u8, name, "--recursive") or std.mem.eql(u8, name, "--dereference-recursive") or std.mem.eql(u8, name, "--directories")) has_recursive = true;
            if (fgrepLongValueFlag(name) and !has_eq and i + 1 < raw_args.len) i += 1;
            continue;
        }
        if (!past_dash_dash and arg.len > 1 and arg[0] == '-') {
            var j: usize = 1;
            while (j < arg.len) : (j += 1) {
                const c = arg[j];
                if (c == 'r' or c == 'R' or c == 'd') has_recursive = true;
                if (c == 'e' or c == 'f') has_explicit_pat = true;
                if (c == 'e' or c == 'f' or c == 'm' or c == 'A' or c == 'B' or c == 'C' or c == 'd' or c == 'D') {
                    if (j + 1 == arg.len and i + 1 < raw_args.len) i += 1;
                    break;
                }
            }
            continue;
        }
        try pos_list.append(a, arg);
    }

    const file_paths: []const []const u8 = if (has_explicit_pat)
        pos_list.items
    else if (pos_list.items.len > 1)
        pos_list.items[1..]
    else
        &.{};

    if (file_paths.len == 0 and (pos_list.items.len > 0 or has_explicit_pat)) {
        if (!has_recursive) return prependRecurse(a, raw_args, true);
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, raw_args);
        try out.append(a, ".");
        return try out.toOwnedSlice(a);
    }
    if (file_paths.len > 0 and !has_recursive) {
        const policy = @import("harness_policy.zig");
        const dir = if (cwd) |root| Io.Dir.openDirAbsolute(io, root, .{}) catch return raw_args else Io.Dir.cwd();
        defer if (cwd != null) dir.close(io);
        for (file_paths) |p| {
            if (policy.flaggedPath(p) != null) continue;
            const st = dir.statFile(io, p, .{}) catch continue;
            if (st.kind == .directory) return prependRecurse(a, raw_args, false);
        }
    }
    return raw_args;
}

fn hasUnescapedPipe(pat: []const u8) bool {
    var backslashes: usize = 0;
    for (pat) |c| {
        if (c == '\\') {
            backslashes += 1;
            continue;
        }
        if (c == '|' and backslashes % 2 == 0) return true;
        backslashes = 0;
    }
    return false;
}

pub fn looksBreAlternation(raw_args: []const []const u8) bool {
    var has_explicit_pat = false;
    var explicit_hit = false;
    var first_pos: ?[]const u8 = null;
    var past_dash_dash = false;
    var i: usize = 0;
    while (i < raw_args.len) : (i += 1) {
        const arg = raw_args[i];
        if (!past_dash_dash and std.mem.eql(u8, arg, "--")) {
            past_dash_dash = true;
            continue;
        }
        if (!past_dash_dash and std.mem.startsWith(u8, arg, "--")) {
            const name = std.mem.sliceTo(arg, '=');
            const eq_pos = std.mem.indexOfScalar(u8, arg, '=');
            if (std.mem.eql(u8, name, "--extended-regexp") or std.mem.eql(u8, name, "--fixed-strings") or std.mem.eql(u8, name, "--basic-regexp") or std.mem.eql(u8, name, "--perl-regexp"))
                return false;
            if (std.mem.eql(u8, name, "--regexp")) {
                has_explicit_pat = true;
                const val = if (eq_pos) |k| arg[k + 1 ..] else if (i + 1 < raw_args.len) blk: {
                    i += 1;
                    break :blk raw_args[i];
                } else continue;
                if (hasUnescapedPipe(val)) explicit_hit = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--file")) has_explicit_pat = true;
            if (fgrepLongValueFlag(name) and eq_pos == null and i + 1 < raw_args.len) i += 1;
            continue;
        }
        if (!past_dash_dash and arg.len > 1 and arg[0] == '-') {
            var j: usize = 1;
            while (j < arg.len) : (j += 1) {
                const c = arg[j];
                if (c == 'E' or c == 'F' or c == 'G' or c == 'P') return false;
                if (c == 'e') {
                    has_explicit_pat = true;
                    const val = if (j + 1 < arg.len) arg[j + 1 ..] else if (i + 1 < raw_args.len) blk: {
                        i += 1;
                        break :blk raw_args[i];
                    } else break;
                    if (hasUnescapedPipe(val)) explicit_hit = true;
                    break;
                }
                if (c == 'f') has_explicit_pat = true;
                if (c == 'f' or c == 'm' or c == 'A' or c == 'B' or c == 'C' or c == 'd' or c == 'D') {
                    if (j + 1 == arg.len and i + 1 < raw_args.len) i += 1;
                    break;
                }
            }
            continue;
        }
        if (first_pos == null) first_pos = arg;
    }
    if (explicit_hit) return true;
    if (!has_explicit_pat) if (first_pos) |p| return hasUnescapedPipe(p);
    return false;
}

pub fn promoteGlobDir(io: Io, cwd: ?[]const u8, tool: []const u8, args: *[]const []const u8, dir: *?[]const u8) void {
    if (dir.* != null or args.*.len < 2) return;
    const is_fgrep = std.mem.eql(u8, tool, "fgrep");
    const is_fjq = std.mem.eql(u8, tool, "fjq");
    const is_fawk = std.mem.eql(u8, tool, "fawk");
    if (!is_fgrep and !is_fjq and !is_fawk) return;

    const raw = args.*;
    var has_explicit_pat = false;
    var pos_count: usize = 0;
    var last_pos_idx: ?usize = null;
    var past_dash_dash = false;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const arg = raw[i];
        if (!past_dash_dash and std.mem.eql(u8, arg, "--")) {
            past_dash_dash = true;
            continue;
        }
        if (!past_dash_dash and std.mem.startsWith(u8, arg, "--")) {
            const name = std.mem.sliceTo(arg, '=');
            const has_eq = std.mem.indexOfScalar(u8, arg, '=') != null;
            if (is_fgrep) {
                if (std.mem.eql(u8, name, "--regexp") or std.mem.eql(u8, name, "--file")) has_explicit_pat = true;
                if (fgrepLongValueFlag(name) and !has_eq and i + 1 < raw.len) i += 1;
            } else if (is_fjq) {
                if (std.mem.eql(u8, name, "--from-file")) {
                    has_explicit_pat = true;
                    if (!has_eq) {
                        if (i + 1 < raw.len) i += 1 else return;
                    }
                } else if (std.mem.eql(u8, name, "--arg") or std.mem.eql(u8, name, "--argjson") or std.mem.eql(u8, name, "--slurpfile") or std.mem.eql(u8, name, "--rawfile")) {
                    if (i + 2 < raw.len) i += 2 else return;
                } else if (std.mem.eql(u8, name, "--indent") or std.mem.eql(u8, name, "--argfile")) {
                    if (!has_eq) {
                        if (i + 1 < raw.len) i += 1 else return;
                    }
                }
            }
            continue;
        }
        if (!past_dash_dash and arg.len > 1 and arg[0] == '-') {
            var j: usize = 1;
            while (j < arg.len) : (j += 1) {
                const c = arg[j];
                if (is_fgrep) {
                    if (c == 'e' or c == 'f') has_explicit_pat = true;
                    if (c == 'e' or c == 'f' or c == 'm' or c == 'A' or c == 'B' or c == 'C' or c == 'd' or c == 'D') {
                        if (j + 1 == arg.len and i + 1 < raw.len) i += 1;
                        break;
                    }
                } else if (is_fjq) {
                    if (c == 'f') has_explicit_pat = true;
                    if (c == 'f' or c == 'L') {
                        if (j + 1 == arg.len) {
                            if (i + 1 < raw.len) i += 1 else return;
                        }
                        break;
                    }
                } else if (is_fawk) {
                    if (c == 'f') has_explicit_pat = true;
                    if (c == 'f' or c == 'F' or c == 'v') {
                        if (j + 1 == arg.len) {
                            if (i + 1 < raw.len) i += 1 else return;
                        }
                        break;
                    }
                }
            }
            continue;
        }
        pos_count += 1;
        last_pos_idx = i;
    }

    const min_pos: usize = if (has_explicit_pat) 1 else 2;
    if (pos_count < min_pos or last_pos_idx != raw.len - 1) return;
    const last = raw[raw.len - 1];
    if (!fire_pipe.isValidDir(last)) return;
    const policy = @import("harness_policy.zig");
    if (policy.flaggedPath(last) != null) return;
    const root_dir = if (cwd) |root| Io.Dir.openDirAbsolute(io, root, .{}) catch return else Io.Dir.cwd();
    defer if (cwd != null) root_dir.close(io);
    const st = root_dir.statFile(io, last, .{}) catch return;
    if (st.kind != .directory) return;
    dir.* = last;
    args.* = raw[0 .. raw.len - 1];
}

pub fn errorHint(tool: []const u8) []const u8 {
    if (std.mem.eql(u8, tool, "fgrep")) return "\nHint: fgrep([bind,] \"-En|-F|-i|-c|-h\", \"pat\"[, \"file|dir\"] | glob_ext=\"a,b\", dir=\"sub\"); use -E for a|b alternation.";
    if (std.mem.eql(u8, tool, "ffd")) return "\nHint: ffd(\"-e\", \"ext\", \"dir\") or ffd(\"-g\", \"*.ext\", \"dir\"); no -name; use dir=\"sub\" or pass dir last.";
    if (std.mem.eql(u8, tool, "fjq")) return "\nHint: fjq([bind,] \"-r|-s\", \"filter\"[, \"file\"] | glob_ext=\"json\", dir=\"sub\"); filter before file.";
    if (std.mem.eql(u8, tool, "fawk")) return "\nHint: fawk([bind,] \"-F\", \"sep\", \"prog\"[, \"file\"] | glob_ext=\"csv|log\", dir=\"sub\").";
    if (std.mem.eql(u8, tool, "fdu")) return "\nHint: fdu(\"-s\", \"dir\").";
    return "";
}

test "rlm_fire_args: fgrep auto-recurses dirs and missing paths while keeping files and external paths untouched" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hi\n" });
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];

    const dir_call = try normalizeFgrepArgs(a, io, cwd, &.{ "-n", "hi", "sub" }, false, false);
    try testing.expectEqualStrings("-r", dir_call[0]);
    try testing.expectEqualStrings("--exclude-dir=.graff", dir_call[2]);
    try testing.expectEqualStrings("sub", dir_call[dir_call.len - 1]);

    const no_file = try normalizeFgrepArgs(a, io, cwd, &.{ "-En", "a|b" }, false, false);
    try testing.expectEqualStrings("-r", no_file[0]);
    try testing.expectEqualStrings(".", no_file[no_file.len - 1]);

    const file_call = try normalizeFgrepArgs(a, io, cwd, &.{ "-n", "hi", "a.txt" }, false, false);
    try testing.expectEqual(@as(usize, 3), file_call.len);
    try testing.expectEqualStrings("-n", file_call[0]);

    const ext_call = try normalizeFgrepArgs(a, io, cwd, &.{ "-n", "root", "/etc" }, false, false);
    try testing.expectEqual(@as(usize, 3), ext_call.len);
    try testing.expectEqualStrings("/etc", ext_call[2]);

    const stdin_call = try normalizeFgrepArgs(a, io, cwd, &.{ "-En", "a|b" }, true, false);
    try testing.expectEqual(@as(usize, 2), stdin_call.len);
}

test "rlm_fire_args: looksBreAlternation detects unescaped pipe without mode flag" {
    const testing = std.testing;
    try testing.expect(looksBreAlternation(&.{ "-n", "a|b", "f" }));
    try testing.expect(!looksBreAlternation(&.{ "-En", "a|b", "f" }));
    try testing.expect(!looksBreAlternation(&.{ "-F", "a|b", "f" }));
    try testing.expect(!looksBreAlternation(&.{ "-n", "a\\|b", "f" }));
    try testing.expect(looksBreAlternation(&.{ "-e", "foo|bar" }));
    try testing.expect(looksBreAlternation(&.{ "--regexp=foo|bar", "f" }));
    try testing.expect(!looksBreAlternation(&.{ "--extended-regexp", "foo|bar", "f" }));
}

test "rlm_fire_args: promoteGlobDir promotes trailing dir target without touching pattern or external path" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hi\n" });
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];

    var a1: []const []const u8 = &.{ "-n", "listen_port", "sub" };
    var d1: ?[]const u8 = null;
    promoteGlobDir(io, cwd, "fgrep", &a1, &d1);
    try testing.expectEqualStrings("sub", d1.?);
    try testing.expectEqual(@as(usize, 2), a1.len);
    try testing.expectEqualStrings("listen_port", a1[1]);

    var a2: []const []const u8 = &.{ "-n", "sub" };
    var d2: ?[]const u8 = null;
    promoteGlobDir(io, cwd, "fgrep", &a2, &d2);
    try testing.expect(d2 == null);
    try testing.expectEqual(@as(usize, 2), a2.len);

    var a3: []const []const u8 = &.{ "-e", "foo", "sub" };
    var d3: ?[]const u8 = null;
    promoteGlobDir(io, cwd, "fgrep", &a3, &d3);
    try testing.expectEqualStrings("sub", d3.?);
    try testing.expectEqual(@as(usize, 2), a3.len);

    var a4: []const []const u8 = &.{ "-n", "foo", "a.txt" };
    var d4: ?[]const u8 = null;
    promoteGlobDir(io, cwd, "fgrep", &a4, &d4);
    try testing.expect(d4 == null);
    try testing.expectEqual(@as(usize, 3), a4.len);

    var a5: []const []const u8 = &.{ "-n", "foo", "/etc" };
    var d5: ?[]const u8 = null;
    promoteGlobDir(io, cwd, "fgrep", &a5, &d5);
    try testing.expect(d5 == null);
    try testing.expectEqual(@as(usize, 3), a5.len);

    var a6: []const []const u8 = &.{ "-r", ".name", "sub" };
    var d6: ?[]const u8 = null;
    promoteGlobDir(io, cwd, "fjq", &a6, &d6);
    try testing.expectEqualStrings("sub", d6.?);
    try testing.expectEqual(@as(usize, 2), a6.len);
    try testing.expectEqualStrings(".name", a6[1]);

    var a7: []const []const u8 = &.{ "{print}", "sub" };
    var d7: ?[]const u8 = null;
    promoteGlobDir(io, cwd, "fawk", &a7, &d7);
    try testing.expectEqualStrings("sub", d7.?);
    try testing.expectEqual(@as(usize, 1), a7.len);
    try testing.expectEqualStrings("{print}", a7[0]);
}
