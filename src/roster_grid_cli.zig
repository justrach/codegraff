//! Launch the standalone grid and benchmark zipapps without a source checkout.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub fn maybeRun(init: std.process.Init) !bool {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 3 or !std.mem.eql(u8, argv[1], "learn") or !std.mem.eql(u8, argv[2], "roster-grid")) return false;
    const code = run(init, argv[3..]) catch |err| std.process.fatal("learn: {s}", .{@errorName(err)});
    if (code != 0) std.process.exit(code);
    return true;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn usablePython(io: Io, path: []const u8, cwd: []const u8) bool {
    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPathFile(io, path, &resolved) catch return false;
    if (std.mem.startsWith(u8, resolved[0..n], cwd) and n > cwd.len and std.fs.path.isSep(resolved[cwd.len])) return false;
    // Never launch the macOS developer-tools installer or Windows Store alias.
    if (builtin.os.tag == .macos and std.mem.eql(u8, resolved[0..n], "/usr/bin/python3")) return false;
    if (builtin.os.tag == .windows and containsIgnoreCase(resolved[0..n], "\\WindowsApps\\")) return false;
    var child = std.process.spawn(io, .{
        .argv = &.{ path, "-I", "-S", "-c", "import sys; sys.exit(sys.version_info < (3, 9))" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn python(init: std.process.Init, arena: std.mem.Allocator) !?[]const u8 {
    const io = init.io;
    const cwd = try std.process.currentPathAlloc(io, arena);
    const search = init.environ_map.get("PATH") orelse "";
    var dirs = std.mem.splitScalar(u8, search, if (builtin.os.tag == .windows) ';' else ':');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        var resolved: [std.fs.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().realPathFile(io, dir, &resolved) catch continue;
        if (std.mem.eql(u8, resolved[0..n], cwd)) continue;
        const names: []const []const u8 = if (builtin.os.tag == .windows) &.{ "python3.exe", "python.exe" } else &.{"python3"};
        for (names) |name| {
            const path = try std.fs.path.join(arena, &.{ dir, name });
            if (usablePython(io, path, cwd)) return path;
        }
    }
    if (builtin.os.tag != .windows) {
        for ([_][]const u8{ "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/Library/Developer/CommandLineTools/usr/bin/python3", "/usr/bin/python3" }) |path| {
            if (usablePython(io, path, cwd)) return path;
        }
    }
    return null;
}

pub fn benchmark(init: std.process.Init, args: []const []const u8, json: bool) !bool {
    if (comptime @import("build_options").minimal) std.process.fatal("benchmark needs a full graff build", .{});
    const policy = @import("no_local_tools.zig");
    if (policy.enabled or policy.envEnables(init.environ_map.get("GRAFF_NO_LOCAL_TOOLS") orelse ""))
        std.process.fatal("benchmark needs local tools", .{});
    const code = launch(init, args, "benchmark.pyz", json) catch |err| switch (err) {
        error.Python39NotFound => std.process.fatal("benchmark requires Python 3.9 or newer", .{}),
        else => std.process.fatal("benchmark: {s}", .{@errorName(err)}),
    };
    if (code != 0) std.process.exit(code);
    return true;
}

pub fn run(init: std.process.Init, args: []const []const u8) !u8 {
    return launch(init, args, "roster_grid.pyz", false);
}

fn launch(init: std.process.Init, args: []const []const u8, comptime app: []const u8, json: bool) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const interpreter = try python(init, arena) orelse return error.Python39NotFound;
    const temp = if (builtin.os.tag == .windows)
        init.environ_map.get("TEMP") orelse init.environ_map.get("TMP") orelse return error.TemporaryDirectoryNotFound
    else
        init.environ_map.get("TMPDIR") orelse "/tmp";
    const root = if (std.fs.path.isAbsolute(temp)) temp else if (builtin.os.tag == .windows) return error.TemporaryDirectoryNotFound else "/tmp";
    var random: [16]u8 = undefined;
    io.random(&random);
    const name = try std.fmt.allocPrint(arena, "graff-" ++ app ++ "-{s}", .{std.fmt.bytesToHex(random, .lower)});
    const dir = try std.fs.path.join(arena, &.{ root, name });
    const permissions: Io.Dir.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
    // Exclusive creation avoids following or reusing an attacker-controlled directory.
    try Io.Dir.cwd().createDir(io, dir, permissions);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const archive = try std.fs.path.join(arena, &.{ dir, app });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = archive, .data = @embedFile(app) });
    const self = try std.process.executablePathAlloc(io, arena);
    defer arena.free(self);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(arena);
    // Do not resolve the interpreter through a PATH containing the cwd.
    try argv.appendSlice(arena, &.{ interpreter, "-I", "-S", archive, "--graff", self });
    if (json) try argv.append(arena, "--json");
    try argv.appendSlice(arena, args);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .inherit, .stdout = .inherit, .stderr = .inherit });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}
