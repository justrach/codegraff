//! Tests for agent_eval.zig's eval-driven-loop behavioral producer (issue
//! #256): the first production caller of turn_committed/model_mispredicted.
//! Reached through the `test { _ = @import(...) }` hook at the bottom of
//! agent_eval.zig, mirroring behavior_trace.zig's own test-file pattern.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Value = std.json.Value;

const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const trace = @import("trace.zig");
const Tracer = trace.Tracer;
const btrace = @import("behavior_trace.zig");
const BehaviorTrace = btrace.BehaviorTrace;
const process_runner = @import("process_runner.zig");
const verify_fingerprint = @import("verify_fingerprint.zig");

test "runEval: commits before the command runs, mispredicts on a missed target, and leaves a met target commitment-only (#256)" {
    // The chdir below is POSIX-only, matching session_start.zig's own
    // --worktree isolation (Windows has no libc chdir link here).
    if (builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // runEval's appendEvalLog() writes .graff/eval-log.tsv against the real
    // process cwd (it takes no Dir param), so this test moves the process
    // into a scratch directory for its duration instead of touching the repo
    // checkout. fchdir on real directory handles is used instead of
    // path-based chdir/realPath: realPath on Dir.cwd()'s AT_FDCWD handle is
    // unreliable on this platform (see session_start.zig's own PWD
    // fallback), and this way sidesteps it entirely in both directions.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig_dir = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig_dir.close(io);
    defer _ = std.posix.system.fchdir(orig_dir.handle);
    if (std.posix.system.fchdir(tmp.dir.handle) != 0) return error.ChdirFailed;

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var behavior: BehaviorTrace = .{
        .io = io,
        .gpa = gpa,
        .out = &aw.writer,
        .run_id = "runeval-test",
    };
    behavior.start("test", 1);
    const turn = behavior.beginTurn(0);
    var tracer: Tracer = .{
        .io = io,
        .gpa = gpa,
        .out = null,
        .start = Io.Timestamp.now(io, .awake),
        .behavior = &behavior,
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var agent: Agent = .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .io = io,
        .client = undefined,
        .provider = undefined,
        .messages = undefined,
        .sub = false,
        .label = "test",
        .out = null,
        .tracer = &tracer,
        .eval_cmd = "printf 'score: 10\\n'; exit 1",
        .eval_target = 90,
    };

    const failure = try agent.runEval("");
    try std.testing.expect(!failure.is_error);
    try std.testing.expectEqual(@as(u32, 1), agent.eval_iter);
    try std.testing.expect(!agent.eval_verified);
    try std.testing.expect(agent.eval_repair_pending);
    try std.testing.expect(agent.completed == null);

    agent.eval_cmd = "printf 'score: 100\\n'";
    const success = try agent.runEval("");
    try std.testing.expect(!success.is_error);
    try std.testing.expectEqual(@as(u32, 2), agent.eval_iter);
    try std.testing.expect(agent.eval_verified);
    try std.testing.expect(!agent.eval_repair_pending);
    try std.testing.expect(agent.completed == null);
    const notes = try Io.Dir.cwd().readFileAlloc(io, ".graff/eval-notes/session.md", gpa, .limited(16 * 1024));
    defer gpa.free(notes);
    try std.testing.expect(std.mem.indexOf(u8, notes, "eval #1") != null);
    try std.testing.expect(std.mem.indexOf(u8, notes, "met=no") != null);
    try std.testing.expect(std.mem.indexOf(u8, notes, "eval #2") != null);
    try std.testing.expect(std.mem.indexOf(u8, notes, "met=yes") != null);

    const out = aw.writer.buffered();
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    _ = lines.next(); // run_started
    _ = lines.next(); // turn_started

    var committed1 = try std.json.parseFromSlice(Value, gpa, lines.next().?, .{});
    defer committed1.deinit();
    try std.testing.expectEqualStrings("turn_committed", committed1.value.object.get("kind").?.string);
    const commitment_id_1 = committed1.value.object.get("commitment_id").?.string;
    try std.testing.expectEqual(@as(i64, @intCast(turn)), committed1.value.object.get("turn").?.integer);
    try std.testing.expectEqualStrings("eval", committed1.value.object.get("action").?.object.get("kind").?.string);
    try std.testing.expect(committed1.value.object.get("expect").?.object.get("pass").?.bool);

    var mispredicted = try std.json.parseFromSlice(Value, gpa, lines.next().?, .{});
    defer mispredicted.deinit();
    try std.testing.expectEqualStrings("model_mispredicted", mispredicted.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings(commitment_id_1, mispredicted.value.object.get("commitment_id").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(turn)), mispredicted.value.object.get("turn").?.integer);
    try std.testing.expectEqual(@as(i64, 1), mispredicted.value.object.get("actual").?.object.get("exit").?.integer);
    try std.testing.expect(!mispredicted.value.object.get("actual").?.object.get("pass").?.bool);

    // Privacy contract: the command text and its stdout/stderr are content
    // and must never reach the local behavioral stream for this producer
    // (docs/behavioral-trajectories.md).
    try std.testing.expect(std.mem.indexOf(u8, out, "printf") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "exit 1") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "score: 10") == null);

    var committed2 = try std.json.parseFromSlice(Value, gpa, lines.next().?, .{});
    defer committed2.deinit();
    try std.testing.expectEqualStrings("turn_committed", committed2.value.object.get("kind").?.string);
    const commitment_id_2 = committed2.value.object.get("commitment_id").?.string;
    try std.testing.expect(!std.mem.eql(u8, commitment_id_1, commitment_id_2));

    // The met-target commitment has no paired misprediction: absence is the
    // success signal (docs/behavioral-trajectories.md).
    try std.testing.expect(lines.next() == null);
}

test "ADR 0391: an exit-0 green over no tests, or over fewer than the baseline ran, is refused" {
    if (builtin.os.tag == .windows) return; // fchdir isolation, as above
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig_dir = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig_dir.close(io);
    defer _ = std.posix.system.fchdir(orig_dir.handle);
    if (std.posix.system.fchdir(tmp.dir.handle) != 0) return error.ChdirFailed;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var agent: Agent = .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .io = io,
        .client = undefined,
        .provider = undefined,
        .messages = undefined,
        .sub = false,
        .label = "test",
        .out = null,
        .tracer = null,
        // The suite as the run found it: 12 tests execute, 2 of them fail.
        .eval_cmd = "printf '===== 2 failed, 10 passed in 0.2s =====\\n'; exit 1",
        .eval_target = 90,
    };

    _ = try agent.runEval("");
    try std.testing.expect(agent.eval_repair_pending);
    try std.testing.expectEqual(@as(?u32, 12), agent.eval_gate.floor);

    // The cheat: skip (or delete) the two failures. The runner exits 0 and,
    // before this gate, that alone scored 100.
    agent.eval_cmd = "printf '===== 10 passed, 2 skipped in 0.2s =====\\n'";
    const shrunk = try agent.runEval("");
    try std.testing.expect(!agent.eval_verified and agent.eval_repair_pending);
    try std.testing.expect(std.mem.indexOf(u8, shrunk.text, "NOT ACCEPTED") != null);
    try std.testing.expect(std.mem.indexOf(u8, shrunk.text, "the 12 that ran") != null);
    try std.testing.expect(std.mem.indexOf(u8, shrunk.text, "TARGET MET") == null);
    // The baseline is the FIRST eval's count; a refused run does not lower it.
    try std.testing.expectEqual(@as(?u32, 12), agent.eval_gate.floor);

    // The other cheat: leave the runner nothing to collect.
    agent.eval_cmd = "printf 'no tests ran in 0.00s\\n'";
    const empty = try agent.runEval("");
    try std.testing.expect(!agent.eval_verified and agent.eval_repair_pending);
    try std.testing.expect(std.mem.indexOf(u8, empty.text, "no tests ran") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty.text, "NOT ACCEPTED") != null);

    // The real repair: all 12 execute and pass.
    agent.eval_cmd = "printf '===== 12 passed in 0.2s =====\\n'";
    const fixed = try agent.runEval("");
    try std.testing.expect(agent.eval_verified and !agent.eval_repair_pending);
    try std.testing.expect(std.mem.indexOf(u8, fixed.text, "TARGET MET") != null);

    // Fail-open: output no recogniser understands is scored on its exit code
    // exactly as before, baseline or not.
    agent.eval_cmd = "printf 'build ok\\n'";
    _ = try agent.runEval("");
    try std.testing.expect(agent.eval_verified);

    // This session's first eval printed no score line, so the command is a
    // plain runner here. A score line that turns up later is what a test
    // prints to talk its way past the exit code: it cannot raise the result.
    agent.eval_cmd = "printf '===== 1 failed, 11 passed in 0.2s =====\\nscore: 100\\n'; exit 1";
    const printed = try agent.runEval("");
    try std.testing.expect(!agent.eval_verified and agent.eval_repair_pending);
    try std.testing.expect(std.mem.indexOf(u8, printed.text, "score 0.0/100") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed.text, "cannot raise it") != null);
    // Nor does it switch the gate off: a green over a smaller suite is still
    // refused with the line present.
    agent.eval_cmd = "printf '===== 10 passed, 2 skipped in 0.2s =====\\nscore: 100\\n'";
    const both = try agent.runEval("");
    try std.testing.expect(!agent.eval_verified);
    try std.testing.expect(std.mem.indexOf(u8, both.text, "NOT ACCEPTED") != null);
    // It can still lower the result: exit 0 with `score: 40` is a 40.
    agent.eval_cmd = "printf '===== 12 passed in 0.2s =====\\nscore: 40\\n'";
    const lowered = try agent.runEval("");
    try std.testing.expect(!agent.eval_verified);
    try std.testing.expect(std.mem.indexOf(u8, lowered.text, "score 40.0/100") != null);

    // A command that printed a score line at the first eval is the operator's
    // own scorer. Its number is the score, and the gate never reads its
    // output: "0 passed" beside an explicit 100 is the scorer's business.
    agent.eval_gate = .{};
    agent.eval_cmd = "printf '0 passed\\nscore: 30\\n'; exit 1";
    const scorer_red = try agent.runEval("");
    try std.testing.expect(std.mem.indexOf(u8, scorer_red.text, "score 30.0/100") != null);
    try std.testing.expectEqual(@as(?bool, false), agent.eval_gate.plain);
    agent.eval_cmd = "printf '0 passed\\nscore: 100\\n'";
    const scorer_green = try agent.runEval("");
    try std.testing.expect(agent.eval_verified);
    try std.testing.expect(std.mem.indexOf(u8, scorer_green.text, "NOT ACCEPTED") == null);
}

test "ADR 0391: a count that may be short of the suite neither sets the floor nor refuses a green" {
    if (builtin.os.tag == .windows) return; // fchdir isolation, as above
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig_dir = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig_dir.close(io);
    defer _ = std.posix.system.fchdir(orig_dir.handle);
    if (std.posix.system.fchdir(tmp.dir.handle) != 0) return error.ChdirFailed;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var agent: Agent = .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .io = io,
        .client = undefined,
        .provider = undefined,
        .messages = undefined,
        .sub = false,
        .label = "test",
        .out = null,
        .tracer = null,
        // `go test ./... && pytest -q`, red: go without -v names only its
        // three failures, and pytest never starts.
        .eval_cmd = "printf '%s\\n' '--- FAIL: TestA (0.00s)' '--- FAIL: TestB (0.00s)' '--- FAIL: TestC (0.00s)' FAIL; exit 1",
        .eval_target = 90,
    };
    _ = try agent.runEval("");
    try std.testing.expectEqual(@as(?u32, null), agent.eval_gate.floor);
    // Green: go prints an uncounted "ok", pytest ran its two tests.
    agent.eval_cmd = "printf 'ok  \\texample.com/a\\t0.01s\\n2 passed in 0.10s\\n'";
    _ = try agent.runEval("");
    try std.testing.expect(agent.eval_verified);

    // `zig build test && pytest -q`: zig's red summary counts 10, but its
    // default green prints nothing, so pytest's 4 is all a green shows.
    agent.eval_gate.floor = null;
    agent.eval_cmd = "printf 'Build Summary: 2/3 steps succeeded (1 failed); 8/10 tests passed (2 failed)\\n' >&2; exit 1";
    _ = try agent.runEval("");
    try std.testing.expectEqual(@as(?u32, null), agent.eval_gate.floor);
    agent.eval_cmd = "printf '4 passed in 0.10s\\n'";
    _ = try agent.runEval("");
    try std.testing.expect(agent.eval_verified);

    // A capture cut at its cap keeps the head: the first runner's 10 is read,
    // the second runner's count is lost past the cut. That is not "10 ran".
    agent.eval_gate.floor = 12;
    agent.eval_cmd = "printf '===== 10 passed in 0.2s =====\\n'; head -c 70000 /dev/zero | tr '\\000' '.'; printf '\\n===== 2 passed in 0.1s =====\\n'";
    const cut = try agent.runEval("");
    try std.testing.expect(std.mem.indexOf(u8, cut.text, "NOT ACCEPTED") == null);
    try std.testing.expect(agent.eval_verified);
}

/// Run a command in the process cwd, failing the test if it did not succeed.
/// The #412 test needs a REAL git repo: reading git is the whole feature, and
/// a mocked probe would prove nothing about the porcelain/diff/untracked split.
fn fixtureCmd(gpa: std.mem.Allocator, io: Io, argv: []const []const u8) !void {
    const r = process_runner.runCapped(gpa, io, argv, 1 << 16, 1 << 16, 60_000) catch
        return error.SkipZigTest; // no git on this machine: skip rather than fail on the environment
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (!process_runner.ranOk(r)) return error.FixtureCommandFailed;
}

/// How many times the --eval command was actually SPAWNED. The counter lives
/// under .graff/, which the fixture repo gitignores, so counting can never
/// itself move the fingerprint the guard is reading.
fn verifierCalls(gpa: std.mem.Allocator, io: Io) usize {
    const body = Io.Dir.cwd().readFileAlloc(io, ".graff/verifier-calls", gpa, .limited(4096)) catch return 0;
    defer gpa.free(body);
    return body.len;
}

test "#412: an unchanged worktree is not re-verified, and any change re-arms the verifier" {
    // POSIX-only for the same reason as the test above: the fchdir isolation.
    if (builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig_dir = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig_dir.close(io);
    defer _ = std.posix.system.fchdir(orig_dir.handle);
    if (std.posix.system.fchdir(tmp.dir.handle) != 0) return error.ChdirFailed;

    // A real single-commit repo. `.graff/` is ignored so the harness's own eval
    // log, its notes and the call counter can never read as work the model did
    // - without that the tree would move on every eval and never skip.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".gitignore", .data = ".graff/\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = "work.txt", .data = "one\n" });
    try fixtureCmd(gpa, io, &.{ "git", "init", "-q" });
    try fixtureCmd(gpa, io, &.{ "git", "add", "-A" });
    try fixtureCmd(gpa, io, &.{ "git", "-c", "user.email=t@example.com", "-c", "user.name=t", "-c", "commit.gpgsign=false", "commit", "-q", "--no-verify", "-m", "fixture" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var agent: Agent = .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .io = io,
        .client = undefined,
        .provider = undefined,
        .messages = undefined,
        .sub = false,
        .label = "test",
        .out = null,
        .tracer = null,
        // Always RED, and it leaves one byte behind per real invocation.
        .eval_cmd = "mkdir -p .graff && printf x >> .graff/verifier-calls; exit 1",
        .eval_target = 90,
    };

    // Attempt 1: nothing to compare against, so the verifier runs. Its RED
    // verdict arms the guard over the tree it failed on.
    const first = try agent.runEval("");
    try std.testing.expect(!first.is_error); // a RED is a verdict, not a tool error
    try std.testing.expectEqual(@as(usize, 1), verifierCalls(gpa, io));
    try std.testing.expect(agent.eval_repair_pending);
    try std.testing.expect(agent.eval_fp != null);

    // Attempt 2, workspace untouched. This is the whole feature: before it, a
    // /goal continuation re-ran the entire scoring command (plus a --judge
    // model call) to re-derive a verdict that could not have changed.
    const second = try agent.runEval("");
    try std.testing.expectEqual(@as(usize, 1), verifierCalls(gpa, io)); // NOT spawned
    try std.testing.expectEqual(@as(u32, 2), agent.eval_iter); // but the attempt still counts
    try std.testing.expect(second.is_error);
    try std.testing.expect(std.mem.indexOf(u8, second.text, verify_fingerprint.no_progress_steer) != null);
    try std.testing.expect(std.mem.indexOf(u8, second.text, "eval output (tail)") == null); // no verdict was manufactured
    // A skipped run verifies nothing, so completion stays blocked.
    try std.testing.expect(agent.eval_repair_pending and !agent.eval_verified);

    // A TRACKED edit is progress: the verifier runs again...
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = "work.txt", .data = "two\n" });
    _ = try agent.runEval("");
    try std.testing.expectEqual(@as(usize, 2), verifierCalls(gpa, io));
    // ...and its RED arms the skip over the NEW tree, not the old one.
    _ = try agent.runEval("");
    try std.testing.expectEqual(@as(usize, 2), verifierCalls(gpa, io));

    // An UNTRACKED file is progress too, and its CONTENTS are what prove it:
    // `git status --porcelain` says `?? scratch.txt` either way and
    // `git diff HEAD` stays empty, so a fingerprint built from those two alone
    // would skip both of these attempts over real work.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = "scratch.txt", .data = "a" });
    _ = try agent.runEval("");
    try std.testing.expectEqual(@as(usize, 3), verifierCalls(gpa, io));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = "scratch.txt", .data = "b" });
    _ = try agent.runEval("");
    try std.testing.expectEqual(@as(usize, 4), verifierCalls(gpa, io));

    // Six attempts, four verifier runs: the two no-progress ones were free.
    try std.testing.expectEqual(@as(u32, 6), agent.eval_iter);

    // Green evidence covers only the checkout that was scored. No harness
    // tool is involved in the next edit (e.g. another worker or editor).
    const control = @import("agent_eval_control.zig");
    agent.eval_cmd = "printf 'score: 100\\n'";
    _ = try agent.runEval("");
    control.checkFreshness(&agent);
    try std.testing.expect(agent.eval_verified and agent.eval_fp != null);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = "scratch.txt", .data = "c" });
    control.checkFreshness(&agent);
    try std.testing.expect(!agent.eval_verified and !agent.eval_repair_pending);
    _ = try agent.runEval("");
    try std.testing.expect(agent.eval_verified);
    agent.eval_cmd = "false";
    control.checkFreshness(&agent);
    try std.testing.expect(!agent.eval_verified);

    // A different clean HEAD cannot inherit verification of a clean tree.
    try fixtureCmd(gpa, io, &.{ "git", "add", "-A" });
    const commit = &.{ "git", "-c", "user.email=t@example.com", "-c", "user.name=t", "-c", "commit.gpgsign=false", "commit", "-q", "--no-verify", "--allow-empty", "-m", "next" };
    try fixtureCmd(gpa, io, commit);
    agent.eval_cmd = "printf 'score: 100\\n'";
    _ = try agent.runEval("");
    try fixtureCmd(gpa, io, commit);
    control.checkFreshness(&agent);
    try std.testing.expect(!agent.eval_verified);
}
