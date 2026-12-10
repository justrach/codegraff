//! Launch the separate fullscreen ACP client before engine startup.
//! Explicit override, then the embedded release client (if any). Unbundled
//! builds look beside graff and on PATH. The launcher never downloads a client.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Io = std.Io;
const tui_install = @import("tui_install.zig");

const binary_name = if (builtin.os.tag == .windows) "graff-tui.exe" else "graff-tui";
const releases = "https://github.com/justrach/nanoui/releases";

/// Inspect raw arguments so UI flags (including --help) never reach graff's
/// parser. `graff -p "tui"` remains a normal prompt.
pub fn maybeRun(init: std.process.Init) !bool {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next();
    const command = it.next() orelse return false;
    if (!std.mem.eql(u8, command, "tui")) return false;

    const a = init.arena.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, binary_name);
    while (it.next()) |arg| {
        // Retired install consent flag; never forward it to the client.
        if (!std.mem.eql(u8, arg, "--yes")) try argv.append(a, arg);
    }

    if (init.environ_map.get("GRAFF_TUI_BIN")) |override| {
        if (!std.fs.path.isAbsolute(override)) std.process.fatal("GRAFF_TUI_BIN must be an absolute executable path", .{});
        argv.items[0] = override;
        launch(init.io, argv.items, null) catch |err| std.process.fatal("cannot launch GRAFF_TUI_BIN: {s}", .{@errorName(err)});
    }

    if (comptime build_options.bundled_tui) {
        const exe = tui_install.materialize(init.io, init.gpa, init.environ_map.get("HOME") orelse "", @embedFile("graff_tui_bundle")) catch |err|
            std.process.fatal("cannot prepare bundled graff-tui: {s}", .{@errorName(err)});
        defer init.gpa.free(exe);
        argv.items[0] = exe;
        const env = try bundleEnvironment(init, a);
        launch(init.io, argv.items, if (env) |*map| map else null) catch |err|
            std.process.fatal("cannot launch bundled graff-tui: {s}", .{@errorName(err)});
    }

    if (std.process.executableDirPathAlloc(init.io, a) catch null) |dir| {
        argv.items[0] = try std.fs.path.join(a, &.{ dir, binary_name });
        launchOrMissing(init.io, argv.items);
    }
    argv.items[0] = binary_name;
    launchOrMissing(init.io, argv.items);
    if (builtin.os.tag == .windows)
        std.process.fatal("{s} is not installed. Install a compatible client manually, put it on PATH, or set GRAFF_TUI_BIN to its absolute path.", .{binary_name});
    std.process.fatal("{s} is not installed. Install it from {s}, put it on PATH, or set GRAFF_TUI_BIN to its absolute path.", .{ binary_name, releases });
}

fn bundleEnvironment(init: std.process.Init, a: std.mem.Allocator) !?std.process.Environ.Map {
    // NanoUI starts `graff acp --safe` by name. Prefer the actual running
    // graff's directory only in the client's environment. If graff was renamed,
    // its location is unavailable, or it cannot be represented in PATH, the
    // bundled client uses the caller's PATH as usual.
    const self = std.process.executablePathAlloc(init.io, a) catch return null;
    if (!std.fs.path.isAbsolute(self) or !std.mem.eql(u8, std.fs.path.basename(self), "graff")) return null;
    const dir = std.fs.path.dirname(self) orelse return null;
    if (std.mem.indexOfScalar(u8, dir, ':') != null) return null;
    var env = try init.environ_map.clone(a);
    errdefer env.deinit();
    const path = init.environ_map.get("PATH") orelse std.Io.Threaded.default_PATH;
    try env.put("PATH", if (path.len == 0) dir else try std.fmt.allocPrint(a, "{s}:{s}", .{ dir, path }));
    return env;
}

/// Launch, returning only when the binary is not there.
fn launchOrMissing(io: Io, argv: []const []const u8) void {
    launch(io, argv, null) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.process.fatal("cannot launch {s}: {s}", .{ argv[0], @errorName(err) }),
    };
}

fn launch(io: Io, argv: []const []const u8, env: ?*const std.process.Environ.Map) !noreturn {
    // POSIX replacement preserves the terminal, process identity, signals,
    // and exit status. Windows has no exec; inherit its handles and wait.
    if (builtin.os.tag != .windows) return std.process.replace(io, .{ .argv = argv, .environ_map = env });
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    std.process.exit(switch (term) {
        .exited => |code| code,
        else => 1,
    });
}

test {
    _ = tui_install;
}
