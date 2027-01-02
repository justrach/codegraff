//! Multi-attempt isolated hill-climb coordinator with shared budget,
//! smallest-reproducer preservation, verified checkpoints, and resume (#2075).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const sandbox = @import("climb_sandbox.zig");
const types = @import("climb_types.zig");
const verify = @import("climb_verify.zig");

const CoordState = struct {
    mu: Io.Mutex = .init,
    coord_arena: Allocator,
    manifest: types.RunManifest,
    repo_root: []const u8,
};

fn reserveAttempt(io: Io, state: *CoordState) bool {
    state.mu.lockUncancelable(io);
    defer state.mu.unlock(io);
    if (state.manifest.budget.exhausted()) return false;
    state.manifest.budget.spent_attempts += 1;
    state.manifest.budget.spent_calls += 1;
    return true;
}

fn recordAttempt(io: Io, arena: Allocator, state: *CoordState, rec: types.AttemptRecord, summary_idx: usize, patch_rel: ?[]const u8, repro_rel: ?[]const u8, finished: bool, accepted_improved: bool) !void {
    state.mu.lockUncancelable(io);
    defer state.mu.unlock(io);
    const ca = state.coord_arena;
    state.manifest.budget.spent_wall_ms += rec.duration_ms;
    state.manifest.budget.spent_tokens += rec.tokens_used;
    try types.appendHistory(io, arena, state.repo_root, state.manifest.run_id, rec);

    const summaries = @constCast(state.manifest.summaries);
    var s = &summaries[summary_idx];
    s.attempts_run += 1;
    if (rec.outcome == .accepted) s.accepted_attempts += 1 else s.rejected_attempts += 1;
    s.passing_checks = rec.passing_checks;
    s.failing_checks = rec.failing_checks;
    s.skipped_checks = rec.skipped_checks;
    s.duration_ms += rec.duration_ms;
    s.calls_used += rec.calls_used;
    s.tokens_used += rec.tokens_used;
    s.latest_diff = try ca.dupe(u8, rec.latest_diff);
    s.stop_reason = try ca.dupe(u8, rec.stop_reason);
    if (repro_rel) |rp| {
        state.manifest.smallest_reproducer_path = try ca.dupe(u8, rp);
    }
    if (accepted_improved) {
        s.current_metric = rec.current_metric;
        s.metric_variance = rec.metric_variance;
        s.verified_sha = try ca.dupe(u8, rec.verified_sha);
        if (patch_rel) |pr| s.patch_rel_path = try ca.dupe(u8, pr);
    }
    if (finished) s.finished = true;
    try types.writeManifest(io, arena, state.repo_root, state.manifest);
}

fn collectChangedAndDiff(gpa: Allocator, io: Io, arena: Allocator, wt_path: []const u8, base_sha: []const u8) !struct { files: []const []const u8, diff: []const u8 } {
    const add_all = try sandbox.runGit(gpa, io, wt_path, &.{ "add", "-N", "." });
    gpa.free(add_all);
    const names_raw = try sandbox.runGit(gpa, io, wt_path, &.{ "diff", "--name-only", base_sha });
    defer gpa.free(names_raw);
    const diff_raw = try sandbox.runGit(gpa, io, wt_path, &.{ "diff", base_sha });
    defer gpa.free(diff_raw);
    var files: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, names_raw, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0) try files.append(arena, try arena.dupe(u8, t));
    }
    return .{ .files = files.items, .diff = try arena.dupe(u8, diff_raw) };
}

fn maybeSaveReproducer(io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, agent_id: []const u8, wt_path: []const u8, repro_file: ?[]const u8) ?[]const u8 {
    const rf = repro_file orelse return null;
    const src = std.fmt.allocPrint(arena, "{s}/{s}", .{ wt_path, rf }) catch return null;
    const bytes = Io.Dir.cwd().readFileAlloc(io, src, arena, .limited(256 * 1024)) catch return null;
    if (bytes.len == 0) return null;
    const rel = std.fmt.allocPrint(arena, "reproducers/min-{s}.txt", .{agent_id}) catch return null;
    const dst = std.fmt.allocPrint(arena, "{s}/{s}/{s}/{s}", .{ repo_root, types.runs_root, run_id, rel }) catch return null;
    const prev = Io.Dir.cwd().readFileAlloc(io, dst, arena, .limited(256 * 1024)) catch null;
    if (prev == null or bytes.len < prev.?.len) {
        if (std.fs.path.dirname(dst)) |d| Io.Dir.cwd().createDirPath(io, d) catch {};
        Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = bytes }) catch return null;
        return rel;
    }
    return rel;
}

fn resetWorktreeTo(gpa: Allocator, io: Io, wt_path: []const u8, sha: []const u8) void {
    if (sandbox.runGit(gpa, io, wt_path, &.{ "reset", "--hard", sha })) |o| gpa.free(o) else |_| {}
    if (sandbox.runGit(gpa, io, wt_path, &.{ "clean", "-fd" })) |o| gpa.free(o) else |_| {}
}

fn commitVerified(gpa: Allocator, io: Io, arena: Allocator, wt_path: []const u8, msg: []const u8) ![]const u8 {
    const a = try sandbox.runGit(gpa, io, wt_path, &.{ "add", "-A" });
    gpa.free(a);
    const c = try sandbox.runGit(gpa, io, wt_path, &.{ "-c", "user.name=codegraff", "-c", "user.email=codegraff@localhost", "commit", "--no-verify", "-m", msg });
    gpa.free(c);
    const h = try sandbox.runGit(gpa, io, wt_path, &.{ "rev-parse", "HEAD" });
    defer gpa.free(h);
    return arena.dupe(u8, std.mem.trim(u8, h, " \t\r\n"));
}

pub fn runBaseline(gpa: Allocator, io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, task: types.TaskSpec, base_env: *const std.process.Environ.Map) !types.BaselineResult {
    const wt_path = try std.fmt.allocPrint(arena, "{s}/.graff/worktrees/climb-{s}-baseline", .{ repo_root, run_id });
    const tmp_dir = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/baseline-tmp", .{ repo_root, types.runs_root, run_id });
    defer sandbox.removeWorktree(gpa, io, repo_root, wt_path);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    try Io.Dir.cwd().createDirPath(io, tmp_dir);
    if (std.fs.path.dirname(wt_path)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    const out = try sandbox.runGit(gpa, io, repo_root, &.{ "worktree", "add", "--detach", wt_path, task.base_sha });
    gpa.free(out);
    const b_env: sandbox.AgentEnv = .{ .agent_id = "baseline", .wt_path = wt_path, .branch = "", .private_root = tmp_dir, .tmp_dir = tmp_dir, .cache_dir = tmp_dir, .home_dir = tmp_dir, .state_dir = tmp_dir, .port_base = 28_000, .isolation = .{ .mode = "worktree_only", .note = "" } };
    var env_map = try sandbox.buildScrubbedEnv(gpa, arena, base_env, b_env, if (task.seeds.len > 0) task.seeds[0] else null);
    defer env_map.deinit();

    if (task.setup_cmd) |s| _ = try sandbox.runShellTracked(gpa, io, arena, wt_path, s, &env_map, tmp_dir, task.check_timeout_ms, null, null, null);
    const repeats = @max(1, task.baseline_repeats);
    var res: types.BaselineResult = .{ .repeats = repeats };
    var r: u32 = 0;
    while (r < repeats) : (r += 1) {
        const totals = try verify.runChecks(gpa, io, arena, wt_path, task.checks, &env_map, tmp_dir, task.check_timeout_ms);
        if (r == 0) {
            res.passing = totals.passing;
            res.failing = totals.failing;
            res.skipped = totals.skipped;
            res.observed_failure = totals.observed_failure;
        }
        if (totals.failing > 0) res.intermittent_failures += 1;
    }
    res.reproduced_on_base = res.intermittent_failures > 0;
    if (task.metric_cmd) |mcmd| {
        const m = try verify.measureMetricSerial(gpa, io, arena, wt_path, mcmd, &env_map, tmp_dir, task.check_timeout_ms, 2);
        res.metric = m.mean;
        res.variance = m.variance;
    }
    return res;
}

fn runAgentWorker(gpa: Allocator, io: Io, state: *CoordState, spec: types.AgentSpec, idx: usize, base_env: *const std.process.Environ.Map) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const task = state.manifest.task;
    const run_id = state.manifest.run_id;
    const env = sandbox.prepareAgent(gpa, io, arena, state.repo_root, run_id, spec.id, task.base_sha, @intCast(idx), base_env) catch return;
    var env_map = sandbox.buildScrubbedEnv(gpa, arena, base_env, env, if (task.seeds.len > 0) task.seeds[0] else null) catch return;
    defer env_map.deinit();

    var start_attempt: u32 = 0;
    var verified_sha: []const u8 = task.base_sha;
    var best_metric: ?f64 = state.manifest.baseline.metric;
    var had_accept = false;
    {
        state.mu.lockUncancelable(io);
        defer state.mu.unlock(io);
        const s = state.manifest.summaries[idx];
        start_attempt = s.attempts_run;
        verified_sha = if (s.verified_sha.len > 0) s.verified_sha else task.base_sha;
        best_metric = s.current_metric orelse state.manifest.baseline.metric;
        had_accept = s.accepted_attempts > 0;
    }
    // Always restore worktree to last verified commit on start / resume.
    resetWorktreeTo(gpa, io, env.wt_path, verified_sha);

    var non_improving: u32 = 0;
    var attempt_i: u32 = start_attempt;
    var final_stop: []const u8 = "completed";
    while (attempt_i < spec.attempt_cmds.len) : (attempt_i += 1) {
        if (sandbox.isCancelMarked(io, arena, state.repo_root, run_id, spec.id)) {
            final_stop = "cancelled";
            break;
        }
        if (!reserveAttempt(io, state)) {
            final_stop = "budget_exhausted";
            break;
        }
        const cmd = spec.attempt_cmds[attempt_i];
        const cmd_res = sandbox.runShellTracked(gpa, io, arena, env.wt_path, cmd, &env_map, env.tmp_dir, task.check_timeout_ms, run_id, spec.id, state.repo_root) catch {
            final_stop = "error";
            break;
        };
        if (cmd_res.cancelled) {
            resetWorktreeTo(gpa, io, env.wt_path, verified_sha);
            const rec: types.AttemptRecord = .{
                .agent_id = spec.id,
                .attempt_index = attempt_i,
                .hypothesis = spec.hypothesis,
                .branch = env.branch,
                .worktree_path = env.wt_path,
                .isolation_mode = env.isolation.mode,
                .duration_ms = cmd_res.duration_ms,
                .calls_used = 1,
                .outcome = .cancelled,
                .stop_reason = "cancelled",
                .verified_sha = verified_sha,
            };
            recordAttempt(io, arena, state, rec, idx, null, null, true, false) catch {};
            return;
        }
        const repro_rel = maybeSaveReproducer(io, arena, state.repo_root, run_id, spec.id, env.wt_path, task.reproducer_file);
        const cd = collectChangedAndDiff(gpa, io, arena, env.wt_path, task.base_sha) catch {
            final_stop = "diff_error";
            break;
        };
        const tag = std.fmt.allocPrint(arena, "{s}-{d}", .{ spec.id, attempt_i }) catch "x";
        const vr = verify.verifyPatch(gpa, io, arena, state.repo_root, run_id, task, spec.allowed_paths, cd.files, cd.diff, base_env, tag) catch verify.VerifyResult{ .outcome = .failed_checks, .diff = cd.diff, .detail = "verify error" };

        var improved = false;
        var patch_rel: ?[]const u8 = null;
        var outcome = vr.outcome;
        var stop_reason: []const u8 = "";
        if (vr.outcome == .accepted) {
            if (task.metric_cmd != null and vr.metric != null and best_metric != null) {
                if (!had_accept or verify.candidateBetter(task.metric_direction, vr.metric.?, best_metric.?)) {
                    improved = true;
                    best_metric = vr.metric;
                } else {
                    outcome = .rejected_worse_metric;
                }
            } else {
                improved = true;
            }
        }
        if (improved) {
            had_accept = true;
            non_improving = 0;
            verified_sha = commitVerified(gpa, io, arena, env.wt_path, std.fmt.allocPrint(arena, "climb({s}): attempt {d}", .{ spec.id, attempt_i }) catch "climb") catch verified_sha;
            const pr = std.fmt.allocPrint(arena, "patches/{s}-best.patch", .{spec.id}) catch null;
            if (pr) |rel| {
                const full = std.fmt.allocPrint(arena, "{s}/{s}/{s}/{s}", .{ state.repo_root, types.runs_root, run_id, rel }) catch null;
                if (full) |fp| {
                    Io.Dir.cwd().writeFile(io, .{ .sub_path = fp, .data = cd.diff }) catch {};
                    patch_rel = rel;
                }
            }
            if (task.metric_cmd == null) stop_reason = "success";
        } else {
            non_improving += 1;
            resetWorktreeTo(gpa, io, env.wt_path, verified_sha);
            if (non_improving >= task.plateau_limit) stop_reason = "plateau";
        }

        const is_done = (stop_reason.len > 0) or (attempt_i + 1 >= spec.attempt_cmds.len);
        if (is_done and stop_reason.len == 0) stop_reason = "exhausted_attempts";
        const rec: types.AttemptRecord = .{
            .agent_id = spec.id,
            .attempt_index = attempt_i,
            .hypothesis = spec.hypothesis,
            .branch = env.branch,
            .worktree_path = env.wt_path,
            .isolation_mode = env.isolation.mode,
            .latest_diff = cd.diff,
            .passing_checks = vr.passing_checks,
            .failing_checks = vr.failing_checks,
            .skipped_checks = vr.skipped_checks,
            .held_out_passed = vr.held_out_passed,
            .baseline_metric = state.manifest.baseline.metric,
            .current_metric = vr.metric,
            .metric_variance = vr.variance,
            .duration_ms = cmd_res.duration_ms,
            .calls_used = 1,
            .outcome = outcome,
            .stop_reason = stop_reason,
            .reproducer_rel_path = repro_rel,
            .verified_sha = verified_sha,
            .detail = vr.detail,
        };
        recordAttempt(io, arena, state, rec, idx, patch_rel, repro_rel, is_done, improved) catch {};
        if (is_done) return;
    }

    state.mu.lockUncancelable(io);
    defer state.mu.unlock(io);
    const summaries = @constCast(state.manifest.summaries);
    summaries[idx].finished = true;
    summaries[idx].stop_reason = final_stop;
    types.writeManifest(io, arena, state.repo_root, state.manifest) catch {};
}

fn selectWinner(manifest: *types.RunManifest) void {
    var best_idx: ?usize = null;
    var tie = false;
    for (manifest.summaries, 0..) |s, i| {
        if (s.accepted_attempts == 0) continue;
        if (best_idx == null) {
            best_idx = i;
            continue;
        }
        const b = manifest.summaries[best_idx.?];
        if (manifest.task.metric_cmd != null and s.current_metric != null and b.current_metric != null) {
            const sm = s.current_metric.?;
            const bm = b.current_metric.?;
            const eps = 1e-9;
            if (@abs(sm - bm) <= eps) {
                tie = true;
            } else if (verify.candidateBetter(manifest.task.metric_direction, sm, bm)) {
                best_idx = i;
                tie = false;
            }
        } else {
            tie = true;
        }
    }
    if (best_idx == null) {
        manifest.winner_agent_id = null;
        manifest.winner_patch_rel_path = null;
        manifest.stop_reason = if (manifest.budget.exhausted()) "budget_exhausted" else "no_winner";
    } else if (tie) {
        manifest.winner_agent_id = null;
        manifest.winner_patch_rel_path = null;
        manifest.stop_reason = "tie";
    } else {
        manifest.winner_agent_id = manifest.summaries[best_idx.?].agent_id;
        manifest.winner_patch_rel_path = manifest.summaries[best_idx.?].patch_rel_path;
        manifest.stop_reason = "winner_verified";
    }
    manifest.status = .completed;
}

fn executeAgents(gpa: Allocator, io: Io, arena: Allocator, state: *CoordState, base_env: *const std.process.Environ.Map) !types.RunManifest {
    var futures: std.ArrayList(Io.Future(void)) = .empty;
    for (state.manifest.agents, 0..) |spec, i| {
        if (state.manifest.summaries[i].finished) continue;
        const f = io.concurrent(runAgentWorker, .{ gpa, io, state, spec, i, base_env }) catch {
            runAgentWorker(gpa, io, state, spec, i, base_env);
            continue;
        };
        try futures.append(arena, f);
    }
    for (futures.items) |*f| f.await(io);
    selectWinner(&state.manifest);
    try types.writeManifest(io, arena, state.repo_root, state.manifest);
    return state.manifest;
}

pub fn startRun(gpa: Allocator, io: Io, arena: Allocator, repo_root: []const u8, spec: types.RunSpec, base_env: *const std.process.Environ.Map) !types.RunManifest {
    const run_id = spec.run_id orelse try types.newRunId(io, arena);
    if (!types.safeId(run_id)) return error.InvalidRunId;
    const iso = sandbox.detectIsolation(io, base_env);
    const baseline = try runBaseline(gpa, io, arena, repo_root, run_id, spec.task, base_env);

    const summaries = try arena.alloc(types.AgentSummary, spec.agents.len);
    for (spec.agents, summaries) |a, *s| {
        s.* = .{
            .agent_id = a.id,
            .hypothesis = a.hypothesis,
            .branch = try std.fmt.allocPrint(arena, "graff/climb/{s}/{s}", .{ run_id, a.id }),
            .worktree_path = try std.fmt.allocPrint(arena, "{s}/.graff/worktrees/climb-{s}-{s}", .{ repo_root, run_id, a.id }),
            .isolation_mode = iso.mode,
            .baseline_metric = baseline.metric,
            .verified_sha = spec.task.base_sha,
        };
    }

    var state: CoordState = .{
        .coord_arena = arena,
        .repo_root = repo_root,
        .manifest = .{
            .run_id = run_id,
            .repo_root = repo_root,
            .task = spec.task,
            .agents = spec.agents,
            .budget = spec.budget,
            .baseline = baseline,
            .isolation_mode = iso.mode,
            .isolation_note = iso.note,
            .status = .running,
            .summaries = summaries,
        },
    };
    try types.writeManifest(io, arena, repo_root, state.manifest);
    return executeAgents(gpa, io, arena, &state, base_env);
}

pub fn resumeRun(gpa: Allocator, io: Io, arena: Allocator, repo_root: []const u8, run_id: []const u8, base_env: *const std.process.Environ.Map) !types.RunManifest {
    var manifest = try types.readManifest(io, arena, repo_root, run_id);
    manifest.status = .running;
    var state: CoordState = .{ .coord_arena = arena, .repo_root = repo_root, .manifest = manifest };
    return executeAgents(gpa, io, arena, &state, base_env);
}
