//! Per-agent worktree, private writable directories, credential-scrubbed env,
//! and process-group lifecycle + single-agent cancellation (#2075).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const agent_worktree = @import("agent_worktree.zig");
const mcp_stdio = @import("mcp_stdio.zig");
const path_lookup = @import("path_lookup.zig");
const process_runner = @import("process_runner.zig");
const types = @import("climb_types.zig");

const posix_groups = builtin.os.tag != .windows and builtin.os.tag != .wasi;

pub const IsolationInfo = struct {
    mode: []const u8,
    note: []const u8,
};

pub fn detectIsolation(io: Io, environ_map: anytype) IsolationInfo {
    const path_env = environ_map.get("PATH") orelse "";
    var buf: [1024]u8 = undefined;
    if (builtin.os.tag == .macos and path_lookup.resolve(io, path_env, "sandbox-exec", &buf) != null) {
        return .{ .mode = "sandbox+worktree", .note = "OS sandbox tool detected (sandbox-exec) alongside isolated git worktree" };
    }
    if (builtin.os.tag == .linux and path_lookup.resolve(io, path_env, "bwrap", &buf) != null) {
        return .{ .mode = "sandbox+worktree", .note = "OS sandbox tool detected (bwrap) alongside isolated git worktree" };
    }
    return .{ .mode = "worktree_only", .note = "only git worktree and process-group isolation are available on this host" };
}

pub const AgentEnv = struct {
    agent_id: []const u8,
    wt_path: []const u8,
    branch: []const u8,
    private_root: []const u8,
    tmp_dir: []const u8,
    cache_dir: []const u8,
    home_dir: []const u8,
    state_dir: []const u8,
    port_base: u16,
    isolation: IsolationInfo,
};

pub const scrubbed_env_keys = [_][]const u8{
    "GH_TOKEN",
    "GITHUB_TOKEN",
    "GITLAB_TOKEN",
    "NPM_TOKEN",
    "CARGO_REGISTRY_TOKEN",
    "PYPI_TOKEN",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "SSH_AUTH_SOCK",
};

pub const CmdResult = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,
    timed_out: bool = false,
    cancelled: bool = false,
    duration_ms: u64 = 0,
};

const ActiveSlot = struct {
    in_use: bool = false,
    key: [128]u8 = undefined,
    key_len: usize = 0,
    pgid: i32 = 0,
    cancelled: bool = false,
};

const max_active = 32;
var g_slots_mu: Io.Mutex = .init;
var g_slots: [max_active]ActiveSlot = @splat(.{});
var g_seq: std.atomic.Value(u32) = .init(0);

fn slotKey(buf: *[128]u8, run_id: []const u8, agent_id: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ run_id, agent_id }) catch "";
}

fn acquireSlot(io: Io, key: []const u8) ?usize {
    g_slots_mu.lockUncancelable(io);
    defer g_slots_mu.unlock(io);
    for (&g_slots, 0..) |*s, i| {
        if (!s.in_use) {
            s.* = .{ .in_use = true, .key_len = @min(key.len, s.key.len), .pgid = 0, .cancelled = false };
            @memcpy(s.key[0..s.key_len], key[0..s.key_len]);
            return i;
        }
    }
    return null;
}

fn setSlotPgid(io: Io, idx: ?usize, pgid: i32) void {
    const i = idx orelse return;
    g_slots_mu.lockUncancelable(io);
    defer g_slots_mu.unlock(io);
    if (g_slots[i].in_use) {
        g_slots[i].pgid = pgid;
        if (g_slots[i].cancelled and pgid > 0) killGroup(pgid, .term);
    }
}

fn slotCancelled(io: Io, idx: ?usize) bool {
    const i = idx orelse return false;
    g_slots_mu.lockUncancelable(io);
    defer g_slots_mu.unlock(io);
    return g_slots[i].in_use and g_slots[i].cancelled;
}

fn releaseSlot(io: Io, idx: ?usize) void {
    const i = idx orelse return;
    g_slots_mu.lockUncancelable(io);
    defer g_slots_mu.unlock(io);
    g_slots[i] = .{};
}

const GroupSignal = enum { term, kill };

fn killGroup(pgid: i32, sig: GroupSignal) void {
    if (comptime !posix_groups) return;
    if (pgid <= 0) return;
    const p_sig: std.posix.SIG = switch (sig) {
        .term => .TERM,
        .kill => .KILL,
    };
    std.posix.kill(-@as(std.posix.pid_t, @intCast(pgid)), p_sig) catch {};
}

/// Cancel one running agent's process group without disturbing siblings or the
/// user's checkout. Also persists a cancel marker for cross-process CLI cancel.
pub fn cancelAgent(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, agent_id: []const u8) bool {
    var kbuf: [128]u8 = undefined;
    const key = slotKey(&kbuf, run_id, agent_id);
    var killed_live = false;
    var pgid_to_kill: i32 = 0;
    {
        g_slots_mu.lockUncancelable(io);
        defer g_slots_mu.unlock(io);
        for (&g_slots) |*s| {
            if (s.in_use and std.mem.eql(u8, s.key[0..s.key_len], key)) {
                s.cancelled = true;
                pgid_to_kill = s.pgid;
                killed_live = true;
                break;
            }
        }
    }
    if (pgid_to_kill > 0) killGroup(pgid_to_kill, .term);
    if (repo_root.len > 0 and types.safeId(run_id) and types.safeId(agent_id)) {
        const marker = std.fmt.allocPrint(arena, "{s}/{s}/{s}/agents/{s}/cancel", .{ repo_root, types.runs_root, run_id, agent_id }) catch return killed_live;
        if (std.fs.path.dirname(marker)) |d| Io.Dir.cwd().createDirPath(io, d) catch {};
        Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "cancelled\n" }) catch {};
        const pgid_file = std.fmt.allocPrint(arena, "{s}/{s}/{s}/agents/{s}/active.pgid", .{ repo_root, types.runs_root, run_id, agent_id }) catch return killed_live;
        if (Io.Dir.cwd().readFileAlloc(io, pgid_file, arena, .limited(64))) |txt| {
            if (std.fmt.parseInt(i32, std.mem.trim(u8, txt, " \t\r\n"), 10)) |pid| {
                if (pid > 0) {
                    killGroup(pid, .term);
                    killed_live = true;
                }
            } else |_| {}
        } else |_| {}
    }
    return killed_live;
}

pub fn isCancelMarked(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, agent_id: []const u8) bool {
    const marker = std.fmt.allocPrint(arena, "{s}/{s}/{s}/agents/{s}/cancel", .{ repo_root, types.runs_root, run_id, agent_id }) catch return false;
    Io.Dir.cwd().access(io, marker, .{}) catch return false;
    return true;
}

pub fn clearCancelMarker(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, agent_id: []const u8) void {
    const marker = std.fmt.allocPrint(arena, "{s}/{s}/{s}/agents/{s}/cancel", .{ repo_root, types.runs_root, run_id, agent_id }) catch return;
    Io.Dir.cwd().deleteFile(io, marker) catch {};
}

pub fn runGit(gpa: Allocator, io: Io, cwd: ?[]const u8, tail: []const []const u8) ![]u8 {
    var buf: [24][]const u8 = undefined;
    const r = try process_runner.runCapped(gpa, io, agent_worktree.safeGitArgv(&buf, cwd, tail), 1 << 20, 64 * 1024, 60_000);
    defer gpa.free(r.stderr);
    if (!process_runner.ranOk(r)) {
        gpa.free(r.stdout);
        return error.GitCommandFailed;
    }
    return r.stdout;
}

pub fn prepareAgent(gpa: Allocator, io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, agent_id: []const u8, base_sha: []const u8, port_index: u16, environ_map: anytype) !AgentEnv {
    if (!types.safeId(run_id) or !types.safeId(agent_id)) return error.InvalidRunId;
    const wt_path = try std.fmt.allocPrint(arena, "{s}/.graff/worktrees/climb-{s}-{s}", .{ repo_root, run_id, agent_id });
    const branch = try std.fmt.allocPrint(arena, "graff/climb/{s}/{s}", .{ run_id, agent_id });
    const cwd = Io.Dir.cwd();
    const exists = if (cwd.statFile(io, wt_path, .{})) |_| true else |_| false;
    if (!exists) {
        if (std.fs.path.dirname(wt_path)) |parent| try cwd.createDirPath(io, parent);
        const out = try runGit(gpa, io, repo_root, &.{ "worktree", "add", "-B", branch, wt_path, base_sha });
        gpa.free(out);
        @import("graff_dir.zig").ensureIgnoreAt(io, repo_root);
        _ = agent_worktree.seedWarmCaches(gpa, io, arena, repo_root, wt_path);
    }
    const private_root = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/agents/{s}", .{ repo_root, types.runs_root, run_id, agent_id });
    const tmp_dir = try std.fmt.allocPrint(arena, "{s}/tmp", .{private_root});
    const cache_dir = try std.fmt.allocPrint(arena, "{s}/cache", .{private_root});
    const home_dir = try std.fmt.allocPrint(arena, "{s}/home", .{private_root});
    const state_dir = try std.fmt.allocPrint(arena, "{s}/state", .{private_root});
    inline for (.{ tmp_dir, cache_dir, home_dir, state_dir }) |d| try cwd.createDirPath(io, d);
    const hash_off: u16 = @intCast(std.hash.Wyhash.hash(0, run_id) % 10_000);
    return .{
        .agent_id = agent_id,
        .wt_path = wt_path,
        .branch = branch,
        .private_root = private_root,
        .tmp_dir = tmp_dir,
        .cache_dir = cache_dir,
        .home_dir = home_dir,
        .state_dir = state_dir,
        .port_base = 20_000 + hash_off + (port_index * 16),
        .isolation = detectIsolation(io, environ_map),
    };
}

pub fn buildScrubbedEnv(gpa: Allocator, arena: Allocator, base_env: *const std.process.Environ.Map, env: AgentEnv, seed: ?[]const u8) !std.process.Environ.Map {
    var out = std.process.Environ.Map.init(gpa);
    errdefer out.deinit();
    var it = base_env.iterator();
    while (it.next()) |e| {
        var blocked = false;
        for (scrubbed_env_keys) |k| if (std.mem.eql(u8, e.key_ptr.*, k)) {
            blocked = true;
            break;
        };
        if (!blocked) try out.put(e.key_ptr.*, e.value_ptr.*);
    }
    try out.put("TMPDIR", env.tmp_dir);
    try out.put("TMP", env.tmp_dir);
    try out.put("TEMP", env.tmp_dir);
    try out.put("XDG_CACHE_HOME", env.cache_dir);
    try out.put("XDG_STATE_HOME", env.state_dir);
    try out.put("HOME", env.home_dir);
    try out.put("PORT", try std.fmt.allocPrint(arena, "{d}", .{env.port_base}));
    try out.put("GRAFF_AGENT_PORT", try std.fmt.allocPrint(arena, "{d}", .{env.port_base}));
    try out.put("GRAFF_CLIMB_AGENT", env.agent_id);
    if (seed) |s| try out.put("GRAFF_CLIMB_SEED", s);
    return out;
}

pub fn removeWorktree(gpa: Allocator, io: Io, repo_root: []const u8, wt_path: []const u8) void {
    const out = runGit(gpa, io, repo_root, &.{ "worktree", "remove", "--force", wt_path }) catch {
        Io.Dir.cwd().deleteTree(io, wt_path) catch {};
        return;
    };
    gpa.free(out);
}

fn readCap(io: Io, arena: Allocator, path: []const u8, cap: usize) []const u8 {
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(cap)) catch return "";
    return data;
}

/// Run a shell command in its own POSIX process group, capturing output into
/// private files so descendant daemons cannot deadlock pipes, and supporting
/// timeout + single-agent cancellation via `-pgid`.
pub fn runShellTracked(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    cwd: []const u8,
    command: []const u8,
    env_map: *std.process.Environ.Map,
    tmp_dir: []const u8,
    timeout_ms: u32,
    run_id: ?[]const u8,
    agent_id: ?[]const u8,
    repo_root: ?[]const u8,
) !CmdResult {
    _ = gpa;
    const t0 = Io.Timestamp.now(io, .awake);
    try Io.Dir.cwd().createDirPath(io, tmp_dir);
    const seq = g_seq.fetchAdd(1, .monotonic);
    const out_path = try std.fmt.allocPrint(arena, "{s}/cmd-{d}.out", .{ tmp_dir, seq });
    const err_path = try std.fmt.allocPrint(arena, "{s}/cmd-{d}.err", .{ tmp_dir, seq });
    const out_file = try Io.Dir.cwd().createFile(io, out_path, .{ .truncate = true });
    const err_file = try Io.Dir.cwd().createFile(io, err_path, .{ .truncate = true });
    defer {
        Io.Dir.cwd().deleteFile(io, out_path) catch {};
        Io.Dir.cwd().deleteFile(io, err_path) catch {};
    }

    var kbuf: [128]u8 = undefined;
    const slot_idx: ?usize = if (run_id != null and agent_id != null) acquireSlot(io, slotKey(&kbuf, run_id.?, agent_id.?)) else null;
    defer releaseSlot(io, slot_idx);

    const shell_bin = if (builtin.os.tag == .windows) "cmd.exe" else "/bin/sh";
    const shell_argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ shell_bin, "/C", command } else &.{ shell_bin, "-c", command };
    var child = try std.process.spawn(io, .{
        .argv = shell_argv,
        .cwd = .{ .path = cwd },
        .environ_map = env_map,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
        .pgid = mcp_stdio.child_pgid,
    });
    out_file.close(io);
    err_file.close(io);

    const raw_pid: i32 = if (comptime posix_groups) (if (child.id) |cid| @intCast(cid) else 0) else 0;
    setSlotPgid(io, slot_idx, raw_pid);
    var pgid_path: ?[]const u8 = null;
    if (raw_pid > 0 and run_id != null and agent_id != null and repo_root != null) {
        pgid_path = std.fmt.allocPrint(arena, "{s}/{s}/{s}/agents/{s}/active.pgid", .{ repo_root.?, types.runs_root, run_id.?, agent_id.? }) catch null;
        if (pgid_path) |pp| {
            if (std.fs.path.dirname(pp)) |d| Io.Dir.cwd().createDirPath(io, d) catch {};
            const ptxt = std.fmt.allocPrint(arena, "{d}\n", .{raw_pid}) catch "";
            Io.Dir.cwd().writeFile(io, .{ .sub_path = pp, .data = ptxt }) catch {};
        }
    }
    defer if (pgid_path) |pp| Io.Dir.cwd().deleteFile(io, pp) catch {};

    var exit_code: i32 = -1;
    var timed_out = false;
    var cancelled = false;

    if (comptime posix_groups) {
        const pid = child.id.?;
        while (true) {
            var status: c_int = 0;
            const rc = std.c.waitpid(@intCast(pid), &status, std.c.W.NOHANG);
            if (rc > 0) {
                const st: u32 = @bitCast(status);
                exit_code = if ((st & 0x7f) == 0) @intCast((st >> 8) & 0xff) else 128 + @as(i32, @intCast(st & 0x7f));
                if (slotCancelled(io, slot_idx) or (repo_root != null and run_id != null and agent_id != null and isCancelMarked(io, arena, repo_root.?, run_id.?, agent_id.?))) {
                    cancelled = true;
                }
                break;
            }
            if (rc == -1 and std.posix.errno(rc) != .INTR) break;
            if (slotCancelled(io, slot_idx) or (repo_root != null and run_id != null and agent_id != null and isCancelMarked(io, arena, repo_root.?, run_id.?, agent_id.?))) {
                cancelled = true;
                break;
            }
            const elapsed_ms: u64 = @intCast(@max(0, t0.untilNow(io, .awake).toMilliseconds()));
            if (timeout_ms > 0 and elapsed_ms >= timeout_ms) {
                timed_out = true;
                break;
            }
            io.sleep(.fromMilliseconds(15), .awake) catch {};
        }
        if (cancelled or timed_out) {
            killGroup(raw_pid, .term);
            var waited: u32 = 0;
            while (waited < 150) : (waited += 15) {
                var st2: c_int = 0;
                if (std.c.waitpid(@intCast(pid), &st2, std.c.W.NOHANG) != 0) break;
                io.sleep(.fromMilliseconds(15), .awake) catch break;
            }
            killGroup(raw_pid, .kill);
            var st3: c_int = 0;
            _ = std.c.waitpid(@intCast(pid), &st3, 0);
        } else {
            // Reap any leftover background descendants in this agent's process group.
            killGroup(raw_pid, .kill);
        }
    } else {
        const term = try child.wait(io);
        exit_code = switch (term) {
            .exited => |c| c,
            else => -1,
        };
    }

    const dur: u64 = @intCast(@max(0, t0.untilNow(io, .awake).toMilliseconds()));
    return .{
        .exit_code = exit_code,
        .stdout = readCap(io, arena, out_path, 64 * 1024),
        .stderr = readCap(io, arena, err_path, 64 * 1024),
        .timed_out = timed_out,
        .cancelled = cancelled,
        .duration_ms = dur,
    };
}
