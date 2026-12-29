//! Automatic release installs for user-owned graff installs.
//!
//! Mirrors nanoharness's updater policy: an eligible install checks for a
//! newer stable release 20 s after start, then hourly on the wall clock with
//! backoff after failures, downloads the pinned tarball, verifies SHA256SUMS
//! and atomically replaces the installed binary for the next launch. This
//! process keeps running its original binary, like `/update install`.
//!
//! `GRAFF_AUTO_UPDATE` (or `HARNESS_AUTO_UPDATE`) controls it: unset or truthy
//! is automatic, `notify` only keeps the existing banner notice, falsy values
//! (`0`, `false`, `no`, `off`) disable automatic installs. `GRAFF_NO_UPDATE_CHECK`
//! turns both checking and installing off. Package-managed, app-bundle and
//! development builds are never replaced.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const update_service = @import("update_service.zig");
const update_target = @import("update_target.zig");

pub const Policy = enum { off, notify, auto };

pub const initial_delay_ms: u64 = 20_000;
pub const check_interval_ms: u64 = 60 * 60 * 1000;
pub const failure_backoff_ms = [_]u64{ 60_000, 5 * 60_000, 15 * 60_000, 30 * 60_000 };

fn falsy(value: []const u8) bool {
    const v = std.mem.trim(u8, value, " \t\r\n");
    return std.ascii.eqlIgnoreCase(v, "0") or std.ascii.eqlIgnoreCase(v, "false") or
        std.ascii.eqlIgnoreCase(v, "no") or std.ascii.eqlIgnoreCase(v, "off");
}

/// `auto_env` is GRAFF_AUTO_UPDATE, `harness_env` HARNESS_AUTO_UPDATE.
pub fn policy(auto_env: ?[]const u8, harness_env: ?[]const u8, skip_check: bool) Policy {
    if (skip_check) return .off;
    const chosen = auto_env orelse harness_env orelse return .auto;
    const value = std.mem.trim(u8, chosen, " \t\r\n");
    if (falsy(value)) return .off;
    if (std.ascii.eqlIgnoreCase(value, "notify")) return .notify;
    return .auto;
}

/// Only user-owned install paths are replaced automatically. Development
/// builds, package managers and app bundles stay report-only, as in nanoharness.
pub fn eligible(exe: []const u8, home: []const u8) bool {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return false;
    // The CodeGraff app owns its managed graff copy (~/.harness/bin/graff);
    // it updates that install itself.
    if (home.len > 0) {
        for ([_][]const u8{ ".harness/bin/", ".harness/app/" }) |rel| {
            var prefix_buf: [std.fs.max_path_bytes]u8 = undefined;
            const prefix = std.fmt.bufPrint(&prefix_buf, "{s}/{s}", .{ home, rel }) catch continue;
            if (std.mem.startsWith(u8, exe, prefix)) return false;
        }
    }
    if (update_target.classify(exe, home) != .supported) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return update_target.resolve(exe, home, &buf).kind == .supported;
}

pub fn delayAfter(kind: update_service.Kind, failures: usize) u64 {
    return switch (kind) {
        .busy, .offline, .malformed, .permission, .verify_failed, .cancelled, .no_consent => blk: {
            const index = @min(failures, failure_backoff_ms.len);
            break :blk if (index >= failure_backoff_ms.len) check_interval_ms else failure_backoff_ms[index];
        },
        else => check_interval_ms,
    };
}

pub const StartOpts = struct {
    io: Io,
    gpa: Allocator,
    auto_update_env: ?[]const u8,
    harness_auto_update_env: ?[]const u8,
    skip_check: bool,
    home: ?[]const u8,
    running_version: []const u8,
};

const alloc = std.heap.smp_allocator;
var started_once = std.atomic.Value(bool).init(false);

const Task = struct {
    target_path: []u8,
    home: []u8,
    running: []u8,

    fn destroy(self: *Task) void {
        alloc.free(self.target_path);
        alloc.free(self.home);
        alloc.free(self.running);
        alloc.destroy(self);
    }

    fn run(self: *Task) void {
        defer self.destroy();
        if (builtin.single_threaded) return;
        var threaded = @import("catalog_bounded.zig").privateThreaded();
        defer threaded.deinit();
        const io = threaded.io();
        var failures: usize = 0;
        var delay_ms: u64 = initial_delay_ms;
        while (true) {
            io.sleep(Io.Duration.fromMilliseconds(@intCast(delay_ms)), .awake) catch return;
            const report = cycle(io, self.target_path, self.home, self.running);
            if (report.kind == .installed) return;
            failures = switch (report.kind) {
                .busy, .offline, .malformed, .permission, .verify_failed, .cancelled, .no_consent => failures + 1,
                else => 0,
            };
            delay_ms = delayAfter(report.kind, if (failures == 0) 0 else failures - 1);
        }
    }
};

fn cycle(io: Io, target_path: []const u8, home: []const u8, running_version: []const u8) update_service.Report {
    const asset_name = update_target.assetName() orelse return .{
        .kind = .unsupported,
        .target = target_path,
        .detail = "automatic updates are unavailable on this platform",
    };
    var agent_buf: [128]u8 = undefined;
    const user_agent = std.fmt.bufPrint(&agent_buf, "simple-harness/{s}", .{running_version}) catch "simple-harness";
    var http: update_service.HttpFetch = .{
        .io = io,
        .gpa = alloc,
        .user_agent = user_agent,
    };
    const opts: update_service.Opts = .{
        .io = io,
        .gpa = alloc,
        .running_version = running_version,
        .target_path = target_path,
        .asset_name = asset_name,
        .fetch = http.fetch(),
        .home = home,
    };
    const viewed = update_service.inspect(opts);
    if (viewed.kind != .available) return viewed;
    return update_service.install(opts, .auto);
}

/// Start the detached updater when policy is automatic and this executable is
/// a user-owned supported install. Never blocks startup and never fails it.
pub fn start(opts: StartOpts) void {
    if (policy(opts.auto_update_env, opts.harness_auto_update_env, opts.skip_check) != .auto) return;
    if (started_once.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
    const home_value = opts.home orelse "";
    if (home_value.len == 0) return;
    const exe = std.process.executablePathAlloc(opts.io, opts.gpa) catch return;
    defer opts.gpa.free(exe);
    if (!eligible(exe, home_value)) return;
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = update_target.resolve(exe, home_value, &target_buf);
    if (resolved.kind != .supported) return;
    const task = alloc.create(Task) catch return;
    task.* = .{
        .target_path = alloc.dupe(u8, resolved.path) catch {
            alloc.destroy(task);
            return;
        },
        .home = alloc.dupe(u8, home_value) catch {
            alloc.free(task.target_path);
            alloc.destroy(task);
            return;
        },
        .running = alloc.dupe(u8, opts.running_version) catch {
            alloc.free(task.target_path);
            alloc.free(task.home);
            alloc.destroy(task);
            return;
        },
    };
    const thread = std.Thread.spawn(.{}, Task.run, .{task}) catch {
        task.destroy();
        return;
    };
    thread.detach();
}

pub fn resetForTest() void {
    started_once.store(false, .release);
}

test "auto update policy mirrors nanoharness env switches" {
    try std.testing.expectEqual(Policy.auto, policy(null, null, false));
    try std.testing.expectEqual(Policy.auto, policy("1", null, false));
    try std.testing.expectEqual(Policy.notify, policy("notify", null, false));
    for ([_][]const u8{ "0", "false", "FALSE", "no", "off" }) |off| {
        try std.testing.expectEqual(Policy.off, policy(off, null, false));
    }
    try std.testing.expectEqual(Policy.off, policy("1", null, true));
    try std.testing.expectEqual(Policy.off, policy(null, "0", false));
}

test "auto update only replaces user-owned installs" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const home = "/Users/me";
    try std.testing.expect(eligible("/Users/me/.local/bin/graff", home));
    try std.testing.expect(!eligible("/Users/me/repo/zig-out/bin/graff", home));
    try std.testing.expect(!eligible("/opt/homebrew/bin/graff", home));
    try std.testing.expect(!eligible("/Applications/CodeGraff.app/Contents/Resources/bin/graff", home));
    try std.testing.expect(!eligible("/Users/me/.harness/bin/graff", home));
}

test "auto update backoff matches nanoharness schedule" {
    try std.testing.expectEqual(@as(u64, 60_000), delayAfter(.offline, 0));
    try std.testing.expectEqual(@as(u64, 300_000), delayAfter(.offline, 1));
    try std.testing.expectEqual(@as(u64, 900_000), delayAfter(.offline, 2));
    try std.testing.expectEqual(@as(u64, 1_800_000), delayAfter(.offline, 3));
    try std.testing.expectEqual(check_interval_ms, delayAfter(.offline, 4));
    try std.testing.expectEqual(check_interval_ms, delayAfter(.current, 0));
    try std.testing.expectEqual(check_interval_ms, delayAfter(.already_installed, 2));
}
