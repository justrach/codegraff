//! `graff climb`: isolated multi-agent hill-climb runs, clean-base
//! verification, headless reproducer replay, redacted GitHub preview/export,
//! and shared CLI/ACP run history (#2075).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const export_mod = @import("climb_export.zig");
const history = @import("climb_history.zig");
const runner = @import("climb_runner.zig");
const sandbox = @import("climb_sandbox.zig");
const types = @import("climb_types.zig");

pub const usage =
    \\graff climb — isolated multi-agent hill-climb and reproducer export
    \\
    \\usage:
    \\  graff climb run --spec <path.json> [--json]
    \\  graff climb resume <run-id> [--json]
    \\  graff climb cancel <run-id> <agent-id>
    \\  graff climb status [--json]
    \\  graff climb history <run-id> [--json]
    \\  graff climb replay <run-id> [--json]
    \\  graff climb export <run-id> [--test-only] [--publish --approve-remote] [--json]
    \\
;

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, flag)) return true;
    return false;
}

fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], flag)) return args[i + 1];
    }
    return null;
}

pub fn repoRoot(io: Io, arena: Allocator) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPath(io, &buf) catch return ".";
    return arena.dupe(u8, buf[0..n]);
}

pub fn runTo(gpa: Allocator, io: Io, arena: Allocator, root: []const u8, environ_map: *const std.process.Environ.Map, args: []const []const u8, out: *Io.Writer) !void {
    if (args.len == 0 or std.mem.eql(u8, args[0], "help") or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        return out.writeAll(usage);
    }
    const sub = args[0];
    const json = hasFlag(args[1..], "--json");

    if (std.mem.eql(u8, sub, "run")) {
        const spec_path = flagValue(args[1..], "--spec") orelse return out.writeAll("usage: graff climb run --spec <path.json> [--json]\n");
        const spec = try types.loadRunSpec(io, arena, spec_path);
        const manifest = try runner.startRun(gpa, io, arena, root, spec, environ_map);
        const view = try types.loadRunView(io, arena, root, manifest.run_id);
        return if (json) history.writeJson(view, out) else history.writeText(view, out);
    }
    if (std.mem.eql(u8, sub, "resume")) {
        if (args.len < 2) return out.writeAll("usage: graff climb resume <run-id> [--json]\n");
        const manifest = try runner.resumeRun(gpa, io, arena, root, args[1], environ_map);
        const view = try types.loadRunView(io, arena, root, manifest.run_id);
        return if (json) history.writeJson(view, out) else history.writeText(view, out);
    }
    if (std.mem.eql(u8, sub, "cancel")) {
        if (args.len < 3) return out.writeAll("usage: graff climb cancel <run-id> <agent-id>\n");
        const killed = sandbox.cancelAgent(io, arena, root, args[1], args[2]);
        try out.print("cancel {s}/{s}: {s}\n", .{ args[1], args[2], if (killed) "signalled" else "marked" });
        return;
    }
    if (std.mem.eql(u8, sub, "status") or std.mem.eql(u8, sub, "list")) {
        const ids = try history.listRunIds(io, arena, root);
        if (json) {
            try std.json.Stringify.value(.{ .runs = ids }, .{}, out);
            return out.writeByte('\n');
        }
        if (ids.len == 0) return out.writeAll("no hill-climb runs recorded\n");
        for (ids) |id| try out.print("{s}\n", .{id});
        return;
    }
    if (std.mem.eql(u8, sub, "history")) {
        if (args.len < 2) return out.writeAll("usage: graff climb history <run-id> [--json]\n");
        const view = try types.loadRunView(io, arena, root, args[1]);
        return if (json) history.writeJson(view, out) else history.writeText(view, out);
    }
    if (std.mem.eql(u8, sub, "replay")) {
        if (args.len < 2) return out.writeAll("usage: graff climb replay <run-id> [--json]\n");
        const res = try export_mod.replay(gpa, io, arena, root, args[1], environ_map);
        if (json) {
            try std.json.Stringify.value(res, .{}, out);
            return out.writeByte('\n');
        }
        try out.print("replay {s} base={s} reproduced={s} (pass={d} fail={d} skip={d})", .{
            res.run_id,
            res.base_sha[0..@min(res.base_sha.len, 12)],
            if (res.reproduced_on_base) "yes" else "no",
            res.base_passing,
            res.base_failing,
            res.base_skipped,
        });
        if (res.winner_checked) try out.print(" winner_passed={s}", .{if (res.winner_passed) "yes" else "no"});
        return out.writeByte('\n');
    }
    if (std.mem.eql(u8, sub, "export")) {
        if (args.len < 2) return out.writeAll("usage: graff climb export <run-id> [--test-only] [--publish --approve-remote] [--json]\n");
        const test_only = hasFlag(args[2..], "--test-only");
        const publish = hasFlag(args[2..], "--publish");
        const approve = hasFlag(args[2..], "--approve-remote");
        const preview = try export_mod.exportRun(gpa, io, arena, root, args[1], test_only, publish, approve);
        if (json) {
            try std.json.Stringify.value(preview, .{}, out);
            return out.writeByte('\n');
        }
        try out.print("# {s}\nmode: {s}  remote_written: {s}  fingerprint: {s}\n", .{
            preview.title,
            preview.mode,
            if (preview.remote_written) "yes" else "no",
            preview.fingerprint,
        });
        if (preview.duplicate_of) |dup| try out.print("duplicate_of: {s}\n", .{dup});
        try out.print("\n{s}\n", .{preview.body_markdown});
        return;
    }
    return out.writeAll(usage);
}

pub fn command(io: Io, gpa: Allocator, arena: Allocator, environ_map: *const std.process.Environ.Map, args: []const []const u8) !void {
    var obuf: [4096]u8 = undefined;
    var ow = Io.File.stdout().writer(io, &obuf);
    const root = try repoRoot(io, arena);
    try runTo(gpa, io, arena, root, environ_map, args, &ow.interface);
    try ow.interface.flush();
}

test {
    _ = @import("climb_tests.zig");
}
