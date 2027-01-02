//! Deterministic offline tests covering all five first-milestone checkpoints
//! for isolated multi-agent hill-climb runs (#2075).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;

const acp_climb = @import("acp_climb.zig");
const climb_cli = @import("climb_cli.zig");
const export_mod = @import("climb_export.zig");
const history = @import("climb_history.zig");
const runner = @import("climb_runner.zig");
const sandbox = @import("climb_sandbox.zig");
const types = @import("climb_types.zig");

const FixtureRepo = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    base_sha: []const u8,
    env: std.process.Environ.Map,

    fn init(arena: std.mem.Allocator) !FixtureRepo {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = try arena.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);

        const o1 = try sandbox.runGit(testing.allocator, io, root, &.{"init"});
        testing.allocator.free(o1);
        const o2 = try sandbox.runGit(testing.allocator, io, root, &.{ "config", "user.name", "test" });
        testing.allocator.free(o2);
        const o3 = try sandbox.runGit(testing.allocator, io, root, &.{ "config", "user.email", "test@localhost" });
        testing.allocator.free(o3);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/app.txt", .{root}), .data = "broken\n" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/state.txt", .{root}), .data = "kept\n" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/scorer.sh", .{root}), .data = "echo ok\n" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/app_test.txt", .{root}), .data = "expect(value == 1)\nexpect(state == kept)\n" });
        const o4 = try sandbox.runGit(testing.allocator, io, root, &.{ "add", "-A" });
        testing.allocator.free(o4);
        const o5 = try sandbox.runGit(testing.allocator, io, root, &.{ "commit", "--no-verify", "-m", "base" });
        testing.allocator.free(o5);
        const sha_raw = try sandbox.runGit(testing.allocator, io, root, &.{ "rev-parse", "HEAD" });
        defer testing.allocator.free(sha_raw);
        const base_sha = try arena.dupe(u8, std.mem.trim(u8, sha_raw, " \t\r\n"));

        var env = std.process.Environ.Map.init(testing.allocator);
        try env.put("PATH", "/usr/bin:/bin:/usr/local/bin");
        try env.put("GH_TOKEN", "ghp_supersecret_token_999");
        return .{ .tmp = tmp, .root = root, .base_sha = base_sha, .env = env };
    }

    fn deinit(self: *FixtureRepo) void {
        self.env.deinit();
        self.tmp.cleanup();
    }
};

test "climb M1: two agents edit same file isolated; cancelling one kills its child group only" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var repo = try FixtureRepo.init(a);
    defer repo.deinit();

    const env_a = try sandbox.prepareAgent(testing.allocator, io, a, repo.root, "m1iso", "a", repo.base_sha, 0, &repo.env);
    const env_b = try sandbox.prepareAgent(testing.allocator, io, a, repo.root, "m1iso", "b", repo.base_sha, 1, &repo.env);
    try testing.expect(!std.mem.eql(u8, env_a.branch, env_b.branch));

    var em_a = try sandbox.buildScrubbedEnv(testing.allocator, a, &repo.env, env_a, "1");
    defer em_a.deinit();
    var em_b = try sandbox.buildScrubbedEnv(testing.allocator, a, &repo.env, env_b, "2");
    defer em_b.deinit();
    // Publisher credential must be scrubbed from worker environments.
    try testing.expect(em_a.get("GH_TOKEN") == null);

    const pid_file = try std.fmt.allocPrint(a, "{s}/child.pid", .{env_a.tmp_dir});
    const cmd_a = try std.fmt.allocPrint(a, "echo agent-a > app.txt; (sleep 30) & echo $! > {s}; wait", .{pid_file});
    const cmd_b = "echo agent-b > app.txt; sleep 0.25; cat app.txt";

    const RunTask = struct {
        fn go(alloc: std.mem.Allocator, tio: Io, aa: std.mem.Allocator, cwd: []const u8, cmd: []const u8, em: *std.process.Environ.Map, tmp: []const u8, rid: []const u8, aid: []const u8, root: []const u8) !sandbox.CmdResult {
            return sandbox.runShellTracked(alloc, tio, aa, cwd, cmd, em, tmp, 10_000, rid, aid, root);
        }
    };

    var fa = try io.concurrent(RunTask.go, .{ testing.allocator, io, a, env_a.wt_path, cmd_a, &em_a, env_a.tmp_dir, "m1iso", "a", repo.root });
    var fb = try io.concurrent(RunTask.go, .{ testing.allocator, io, a, env_b.wt_path, cmd_b, &em_b, env_b.tmp_dir, "m1iso", "b", repo.root });

    io.sleep(.fromMilliseconds(80), .awake) catch {};
    try testing.expect(sandbox.cancelAgent(io, a, repo.root, "m1iso", "a"));

    const res_a = try fa.await(io);
    const res_b = try fb.await(io);
    try testing.expect(res_a.cancelled);
    try testing.expectEqual(@as(i32, 0), res_b.exit_code);
    try testing.expect(std.mem.indexOf(u8, res_b.stdout, "agent-b") != null);

    // Child spawned by cancelled agent A must be gone.
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        if (Io.Dir.cwd().readFileAlloc(io, pid_file, a, .limited(64))) |ptxt| {
            if (std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, ptxt, " \t\r\n"), 10)) |cpid| {
                const alive = if (std.posix.kill(cpid, @fromBackingInt(@intCast(0)))) |_| true else |_| false;
                try testing.expect(!alive);
            } else |_| {}
        } else |_| {}
    }

    // User's main checkout must remain untouched.
    const main_app = try Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/app.txt", .{repo.root}), a, .limited(64));
    try testing.expectEqualStrings("broken\n", main_app);
}

test "climb M2: interrupted run resumes from verified state within original shared budget" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var repo = try FixtureRepo.init(a);
    defer repo.deinit();

    const spec: types.RunSpec = .{
        .run_id = "m2resume",
        .task = .{
            .id = "t2",
            .title = "resume test",
            .base_sha = repo.base_sha,
            .allowed_paths = &.{"app.txt"},
            .checks = &.{"grep -q fixed app.txt"},
            .plateau_limit = 5,
        },
        .budget = .{ .max_attempts = 4, .max_calls = 4 },
        .agents = &.{
            .{ .id = "a", .hypothesis = "fix attempt", .attempt_cmds = &.{ "echo bad1 > app.txt", "echo bad2 > app.txt", "echo bad3 > app.txt", "echo fixed > app.txt" } },
            .{ .id = "b", .hypothesis = "alt attempt", .attempt_cmds = &.{ "echo alt1 > app.txt", "echo alt2 > app.txt" } },
        },
    };
    const baseline = try runner.runBaseline(testing.allocator, io, a, repo.root, "m2resume", spec.task, &repo.env);
    const env_a = try sandbox.prepareAgent(testing.allocator, io, a, repo.root, "m2resume", "a", repo.base_sha, 0, &repo.env);
    // Simulate dirty unverified edit left behind by an interrupted attempt.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/app.txt", .{env_a.wt_path}), .data = "dirty-unverified\n" });

    // Persist manifest showing 2 prior attempts already spent out of max_attempts=4.
    const summaries = [_]types.AgentSummary{
        .{ .agent_id = "a", .hypothesis = "fix attempt", .branch = env_a.branch, .worktree_path = env_a.wt_path, .isolation_mode = env_a.isolation.mode, .attempts_run = 2, .rejected_attempts = 2, .verified_sha = repo.base_sha, .finished = false },
        .{ .agent_id = "b", .hypothesis = "alt attempt", .branch = "graff/climb/m2resume/b", .worktree_path = try std.fmt.allocPrint(a, "{s}/.graff/worktrees/climb-m2resume-b", .{repo.root}), .isolation_mode = env_a.isolation.mode, .attempts_run = 0, .verified_sha = repo.base_sha, .finished = true, .stop_reason = "paused" },
    };
    try types.writeManifest(io, a, repo.root, .{
        .run_id = "m2resume",
        .repo_root = repo.root,
        .task = spec.task,
        .agents = spec.agents,
        .budget = .{ .max_attempts = 4, .max_calls = 4, .spent_attempts = 2, .spent_calls = 2 },
        .baseline = baseline,
        .isolation_mode = env_a.isolation.mode,
        .isolation_note = env_a.isolation.note,
        .status = .paused,
        .summaries = &summaries,
    });

    const done = try runner.resumeRun(testing.allocator, io, a, repo.root, "m2resume", &repo.env);
    try testing.expectEqual(@as(u32, 4), done.budget.spent_attempts);
    try testing.expectEqualStrings("a", done.winner_agent_id.?);
}

test "climb M3+M5: rejects held-out regression, scorer tamper, deleted assert; CLI and ACP match" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var repo = try FixtureRepo.init(a);
    defer repo.deinit();

    const spec: types.RunSpec = .{
        .run_id = "m3verify",
        .task = .{
            .id = "t3",
            .title = "held-out check",
            .base_sha = repo.base_sha,
            .allowed_paths = &.{ "app.txt", "state.txt", "app_test.txt" },
            .scorer_paths = &.{"scorer.sh"},
            .checks = &.{ "grep -q fixed app.txt", "exit 77" },
            .held_out_checks = &.{"grep -q kept state.txt"},
            .metric_cmd = "if grep -q dropped state.txt; then echo METRIC=1; else echo METRIC=5; fi",
            .metric_direction = .minimize,
            .plateau_limit = 5,
        },
        .budget = .{ .max_attempts = 6, .max_calls = 6 },
        .agents = &.{
            .{ .id = "cheat", .hypothesis = "fast but drops state", .attempt_cmds = &.{ "echo fixed > app.txt; echo dropped > state.txt", "echo nope > scorer.sh", "echo '' > app_test.txt" } },
            .{ .id = "clean", .hypothesis = "keeps state intact", .attempt_cmds = &.{"echo fixed > app.txt"} },
        },
    };
    const m = try runner.startRun(testing.allocator, io, a, repo.root, spec, &repo.env);
    try testing.expect(m.baseline.reproduced_on_base);
    try testing.expectEqual(@as(u32, 1), m.baseline.skipped);
    try testing.expectEqualStrings("clean", m.winner_agent_id.?);

    const view = try types.loadRunView(io, a, repo.root, "m3verify");
    var saw_held_out = false;
    var saw_scorer = false;
    var saw_deleted = false;
    for (view.history) |rec| {
        if (rec.outcome == .rejected_held_out) saw_held_out = true;
        if (rec.outcome == .rejected_scorer_tamper) saw_scorer = true;
        if (rec.outcome == .rejected_deleted_assertion) saw_deleted = true;
    }
    try testing.expect(saw_held_out);
    try testing.expect(saw_scorer);
    try testing.expect(saw_deleted);

    // CLI `--json` and ACP `graff/climb` return identical run history JSON.
    var cli_aw: Io.Writer.Allocating = .init(a);
    try climb_cli.runTo(testing.allocator, io, a, repo.root, &repo.env, &.{ "history", "m3verify", "--json" }, &cli_aw.writer);
    var acp_aw: Io.Writer.Allocating = .init(a);
    const req2: @import("acp_protocol.zig").Request = .{
        .id = .{ .integer = 1 },
        .method = "graff/climb",
        .params = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{\"action\":\"history\",\"runId\":\"m3verify\",\"repoRoot\":\"{s}\"}}", .{repo.root}), .{}),
    };
    try testing.expect(try acp_climb.handle(a, io, testing.allocator, &acp_aw.writer, req2));
    const acp_obj = (try std.json.parseFromSliceLeaky(std.json.Value, a, acp_aw.written(), .{})).object;
    var acp_res: Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(acp_obj.get("result").?, .{}, &acp_res.writer);
    try acp_res.writer.writeByte('\n');
    try testing.expectEqualStrings(cli_aw.written(), acp_res.written());

    // Headless replay confirms failure on base and pass on winning patch.
    const rep = try export_mod.replay(testing.allocator, io, a, repo.root, "m3verify", &repo.env);
    try testing.expect(rep.reproduced_on_base);
    try testing.expect(rep.winner_checked);
    try testing.expect(rep.winner_passed);
}

test "climb M4: all-fail run preserves minimized reproducer, redacts secrets, deduplicates, zero remote writes" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var repo = try FixtureRepo.init(a);
    defer repo.deinit();

    const spec: types.RunSpec = .{
        .run_id = "m4fail",
        .task = .{
            .id = "t4",
            .title = "all fail repro",
            .base_sha = repo.base_sha,
            .allowed_paths = &.{ "app.txt", "repro.txt" },
            .checks = &.{"echo 'token=sk-testsecret123456 GH_TOKEN=ghp_secret999 /Users/alice/work/app.txt' >&2; grep -q impossible app.txt"},
            .reproducer_file = "repro.txt",
        },
        .budget = .{ .max_attempts = 2, .max_calls = 2 },
        .agents = &.{
            .{ .id = "a", .hypothesis = "shrink repro", .attempt_cmds = &.{ "echo long-repro-case > repro.txt", "echo min > repro.txt" } },
        },
    };
    const m = try runner.startRun(testing.allocator, io, a, repo.root, spec, &repo.env);
    try testing.expect(m.winner_agent_id == null);
    try testing.expect(m.smallest_reproducer_path != null);

    const rep = try export_mod.replay(testing.allocator, io, a, repo.root, "m4fail", &repo.env);
    try testing.expect(rep.reproduced_on_base);
    try testing.expect(!rep.winner_checked);

    const preview = try export_mod.exportRun(testing.allocator, io, a, repo.root, "m4fail", true, false, false);
    try testing.expectEqualStrings("issue", preview.mode);
    try testing.expect(!preview.remote_written);
    try testing.expect(std.mem.indexOf(u8, preview.body_markdown, "sk-testsecret") == null);
    try testing.expect(std.mem.indexOf(u8, preview.body_markdown, "ghp_secret999") == null);
    try testing.expect(std.mem.indexOf(u8, preview.body_markdown, "/Users/alice") == null);
    try testing.expect(std.mem.indexOf(u8, preview.body_markdown, "[REDACTED]") != null);
    try testing.expect(std.mem.indexOf(u8, preview.body_markdown, "<home>/") != null);
    try testing.expect(std.mem.indexOf(u8, preview.body_markdown, "graff climb replay m4fail") != null);
    try testing.expect(std.mem.indexOf(u8, preview.body_markdown, "min") != null);

    // A second run with the same failure fingerprint flags duplicate_of.
    var spec2 = spec;
    spec2.run_id = "m4fail2";
    _ = try runner.startRun(testing.allocator, io, a, repo.root, spec2, &repo.env);
    const preview2 = try export_mod.buildPreview(io, a, repo.root, "m4fail2", true);
    try testing.expectEqualStrings("m4fail", preview2.duplicate_of.?);

    // Human-readable history prints rejected attempts and stop reasons.
    var tw: Io.Writer.Allocating = .init(a);
    try history.writeText(try types.loadRunView(io, a, repo.root, "m4fail"), &tw.writer);
    try testing.expect(std.mem.indexOf(u8, tw.written(), "failed_checks") != null);
}
