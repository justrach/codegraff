//! What a plain test runner said it ran, read off its own summary line.
//!
//! `--eval` pointed at a bare runner (`pytest -q`, `cargo test`, `zig build
//! test`) is scored from the exit code (#367): 0 is a pass. An exit code says
//! the runner was satisfied, not that it ran anything, so two edits turn a
//! red suite green without fixing it: remove or skip the failing tests, or
//! leave the runner with nothing to collect. `Gate` refuses both. It applies
//! only to an exit-derived score; a command that prints `score: N` is the
//! operator's own scorer and is never second-guessed.
//!
//! Fail-open by construction: output no recogniser understands yields `null`,
//! and a null tally passes the gate exactly as it did before this file. A
//! recogniser matches the runner's whole summary line, never a phrase inside
//! some other line: a red run prints what its tests saw (assertion diffs,
//! captured logs), and a "4 passed" in there counted as tests would raise the
//! floor above anything the fixed suite can reach.
//! Tests live in eval_tally_tests.zig.

const std = @import("std");

pub const Tally = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    /// False when more tests may have run than were read: the capture was
    /// cut at its cap, the build cache left passing test steps out of the
    /// summary (`zig build`), part of the output ran tests without printing a
    /// count (`go test` without -v), or the runner re-ran only a subset
    /// (`pytest --lf`). Such a count never refuses a green and never sets
    /// the floor; it is not a count of the suite.
    complete: bool = true,

    /// Tests that EXECUTED. Skipped and ignored tests are not in it, which is
    /// the point: marking a failing test skipped must lower this number.
    pub fn ran(self: Tally) u32 {
        return self.passed +| self.failed;
    }
};

pub const Gate = enum {
    ok,
    /// Exit 0, and the runner's own summary says zero tests executed.
    none_ran,
    /// Exit 0 over fewer executed tests than this session's first eval ran.
    shrunk,
};

/// `floor` is the executed count at the first eval of this session that ran
/// anything (red or green), i.e. the suite as it stood before the repair.
pub fn gate(tally: ?Tally, exit_code: i32, floor: ?u32) Gate {
    if (exit_code != 0) return .ok;
    const t = tally orelse return .ok;
    if (!t.complete) return .ok;
    if (t.ran() == 0) return .none_ran;
    if (floor) |f| if (t.ran() < f) return .shrunk;
    return .ok;
}

/// The floor an eval sets when none is set yet: its executed count, if that
/// count is the whole suite's and is not zero.
pub fn floorFrom(tally: ?Tally) ?u32 {
    const t = tally orelse return null;
    if (!t.complete or t.ran() == 0) return null;
    return t.ran();
}

/// What a session's first eval fixes for the evals after it.
pub const Session = struct {
    /// Executed tests at the first eval that counted a whole suite.
    floor: ?u32 = null,
    /// True when the first eval that ran to an exit printed no score line:
    /// here the command is a plain runner, and it stays one. Null until then.
    plain: ?bool = null,
};

/// The deterministic score of one eval. A command that printed a score line
/// at the first eval is the operator's scorer and its number stands. A plain
/// runner is scored by its exit code and the gate; if a score line turns up in
/// its output later (a test can print one), that line may lower the result and
/// never raise it, so printing `score: 100` does not turn a red run green.
pub fn score(plain: bool, parsed: ?f64, exit_code: i32, g: Gate) f64 {
    const by_exit: f64 = if (exit_code == 0 and g == .ok) 100 else 0;
    const p = parsed orelse return by_exit;
    return if (plain) @min(p, by_exit) else p;
}

/// The model-facing sentence for a refused green. `buf` backs the result.
pub fn refusal(buf: []u8, g: Gate, tally: ?Tally, floor: ?u32) []const u8 {
    return switch (g) {
        .ok => "",
        .none_ran => "the command exited 0 but its own summary reports that no tests ran. A verifier that ran nothing has verified nothing; restore or fix test discovery.",
        .shrunk => std.fmt.bufPrint(
            buf,
            "the command exited 0 over {d} executed test(s), fewer than the {d} that ran at this session's first eval. A green over a smaller suite is not accepted: restore the removed or skipped tests and fix the code instead. If the tests were removed on purpose, the operator restarts the run, which takes a new baseline.",
            .{ if (tally) |t| t.ran() else 0, floor orelse 0 },
        ) catch "the command exited 0 over fewer executed tests than this session's first eval ran.",
    };
}

/// The number written immediately before `at`, allowing spaces between
/// ("12 passed", "12  passing"). Null when the preceding token is not a number.
fn numberBefore(line: []const u8, at: usize) ?u32 {
    var end = at;
    while (end > 0 and line[end - 1] == ' ') end -= 1;
    var start = end;
    while (start > 0 and std.ascii.isDigit(line[start - 1])) start -= 1;
    if (start == end) return null;
    return std.fmt.parseInt(u32, line[start..end], 10) catch null;
}

/// The number written immediately after `at`, allowing spaces and one
/// separator between ("pass 5", "failures=2", "Passed: 5").
fn numberAfter(line: []const u8, at: usize) ?u32 {
    var start = at;
    while (start < line.len and (line[start] == ' ' or line[start] == ':' or line[start] == '=')) start += 1;
    var end = start;
    while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
    if (start == end) return null;
    return std.fmt.parseInt(u32, line[start..end], 10) catch null;
}

/// `<N> <word>` anywhere on the line, where `word` ends at a non-letter (so
/// "passed" does not match inside "bypassed" and "fail" not inside "failed").
/// Used only inside a line already anchored to one runner's summary.
fn countBefore(line: []const u8, word: []const u8) ?u32 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, word)) |i| {
        from = i + word.len;
        const tail_ok = from >= line.len or !std.ascii.isAlphabetic(line[from]);
        const head_ok = i > 0 and line[i - 1] == ' ';
        if (tail_ok and head_ok) if (numberBefore(line, i)) |n| return n;
    }
    return null;
}

/// The text a terminal shows for `raw`: what follows the last carriage
/// return (a redraw), with ANSI escape sequences removed. Null for a line
/// longer than `buf`, which is never a summary.
fn visible(buf: []u8, raw: []const u8) ?[]const u8 {
    var s = std.mem.trimEnd(u8, raw, "\r");
    if (std.mem.lastIndexOfScalar(u8, s, '\r')) |i| s = s[i + 1 ..];
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = escapeEnd(s, i);
            continue;
        }
        if (n == buf.len) return null;
        buf[n] = s[i];
        n += 1;
        i += 1;
    }
    return buf[0..n];
}

fn escapeEnd(s: []const u8, at: usize) usize {
    if (at + 1 >= s.len) return s.len;
    var j = at + 2;
    switch (s[at + 1]) {
        // CSI (colours, erase): parameter bytes, then one final byte in @..~.
        '[' => {
            while (j < s.len and (s[j] < 0x40 or s[j] > 0x7e)) j += 1;
            return @min(j + 1, s.len);
        },
        // OSC (hyperlinks): ends at BEL or ESC \.
        ']' => {
            while (j < s.len) : (j += 1) {
                if (s[j] == 0x07) return j + 1;
                if (s[j] == 0x1b and j + 1 < s.len and s[j + 1] == '\\') return j + 2;
            }
            return s.len;
        },
        // Charset designation: zig's build tree draws its glyphs this way.
        '(', ')' => return @min(j + 1, s.len),
        else => return j,
    }
}

fn oneOf(word: []const u8, comptime words: []const []const u8) bool {
    inline for (words) |w| if (std.mem.eql(u8, word, w)) return true;
    return false;
}

/// "0.12s", "0.12 seconds", "30ms": the duration closing a count line.
fn isDuration(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
    if (i == 0) return false;
    return oneOf(s[i..], &.{ "s", "ms", " seconds", " second" });
}

const Counts = struct {
    passed: ?u32 = null,
    failed: u32 = 0,
    total: ?u32 = null,
    bad: ?u32 = null,
    skipped: u32 = 0,
    /// Which kinds of count the line carries (`kind_*` bits).
    kinds: u4 = 0,
};

const kind_passed: u4 = 1;
const kind_failed: u4 = 2;
const kind_flaky: u4 = 4;
const kind_total: u4 = 8;

/// A line that is nothing but a runner's counts: pytest's final line
/// ("== 1 failed, 3 passed, 2 skipped in 0.12s =="), mocha and playwright
/// ("12 passing (30ms)", "1 flaky"), bun (" 5 pass"), zig's test runner
/// ("10 passed; 1 skipped; 1 failed."), rspec ("5 examples, 1 failure, 2
/// pending") and minitest ("5 runs, 9 assertions, 1 failures, 0 errors, 2
/// skips"). Every item must be `<N> <words>`, so a diff line ("E  - 4 passed")
/// or a log line that merely contains "40 passed" is not one.
fn countLine(line: []const u8) ?Counts {
    var s = std.mem.trim(u8, line, " =");
    s = std.mem.trimEnd(u8, s, ".");
    if (s.len > 0 and s[s.len - 1] == ')') s = s[0 .. std.mem.lastIndexOf(u8, s, " (") orelse return null];
    if (std.mem.lastIndexOf(u8, s, " in ")) |i| {
        if (!isDuration(s[i + 4 ..])) return null;
        s = s[0..i];
    }
    var c: Counts = .{};
    var any = false;
    var items = std.mem.tokenizeAny(u8, s, ",;");
    while (items.next()) |raw_item| {
        const item = std.mem.trim(u8, raw_item, " ");
        var d: usize = 0;
        while (d < item.len and std.ascii.isDigit(item[d])) d += 1;
        if (d == 0 or d == item.len or item[d] != ' ') return null;
        const n = std.fmt.parseInt(u32, item[0..d], 10) catch return null;
        const word = std.mem.trim(u8, item[d..], " ");
        for (word) |ch| if (!(std.ascii.isAlphabetic(ch) or ch == ' ' or ch == '(' or ch == ')' or ch == '-')) return null;
        any = true;
        // "flaky" (playwright): failed once, passed on retry. It executed.
        if (oneOf(word, &.{ "passed", "passing", "pass", "flaky" })) {
            c.passed = (c.passed orelse 0) +| n;
            c.kinds |= if (std.mem.eql(u8, word, "flaky")) kind_flaky else kind_passed;
        } else if (oneOf(word, &.{ "failed", "failing", "fail" })) {
            c.failed +|= n;
            c.kinds |= kind_failed;
        } else if (oneOf(word, &.{ "examples", "example", "runs" })) {
            c.total = (c.total orelse 0) +| n;
            c.kinds |= kind_total;
        } else if (oneOf(word, &.{ "failures", "failure", "errors", "error" })) {
            c.bad = (c.bad orelse 0) +| n;
        } else if (oneOf(word, &.{ "pending", "skips" })) {
            c.skipped +|= n;
        }
    }
    return if (any) c else null;
}

const Acc = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    counted: bool = false,
    /// The runner said outright that nothing was collected or executed.
    said_none: bool = false,
    /// Tests ran but the runner printed no count (`go test` without -v).
    uncounted: bool = false,
    /// A count was read that can be short of what really ran (see Tally).
    partial: bool = false,
    /// `go test` printed `--- PASS/FAIL` lines; with no `=== RUN` line they
    /// are only the failures (no -v), not the package's tests.
    go_counted: bool = false,
    go_verbose: bool = false,
    /// unittest printed "Ran N tests"; its OK/FAILED line amends that count.
    unittest_ran: bool = false,
    /// mocha files a failed after-hook, or an uncaught error, as one more
    /// failing entry although no test is behind it.
    not_tests: u32 = 0,
    /// Kinds of count already read off a bare count line. A second line of
    /// the same kind means one of the two is not the summary.
    count_kinds: u4 = 0,

    fn add(self: *Acc, p: u32, f: u32) void {
        self.passed +|= p;
        self.failed +|= f;
        self.counted = true;
    }
};

/// Whole-line verdicts that nothing ran. Phrases, not substrings: a log line
/// mentioning "no tests ran" for one shard is not the runner's verdict.
fn saysNone(line: []const u8) bool {
    const bare = std.mem.trim(u8, line, " =");
    if (std.mem.startsWith(u8, bare, "no tests ran in ")) return true; // pytest
    if (std.mem.eql(u8, line, "collected 0 items") or std.mem.startsWith(u8, line, "collected 0 items /")) return true; // pytest
    if (std.mem.eql(u8, line, "NO TESTS RAN") or std.mem.startsWith(u8, line, "NO TESTS RAN (")) return true; // unittest
    if (std.mem.startsWith(u8, line, "No tests executed!")) return true; // phpunit
    if (std.mem.startsWith(u8, line, "No tests found, exiting with code")) return true; // jest
    if (std.mem.startsWith(u8, line, "No test files found, exiting with code")) return true; // vitest
    if (std.mem.startsWith(u8, line, "ok") and std.mem.endsWith(u8, line, "[no tests to run]")) return true; // go
    if (std.mem.startsWith(u8, line, "?") and std.mem.endsWith(u8, line, "[no test files]")) return true; // go
    return false;
}

/// The runner selected a subset of the suite on its own: a smaller count
/// than the last run is then expected, not a sign of removed tests.
fn saysSubset(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "run-last-failure:") or // pytest --lf / --ff
        std.mem.startsWith(u8, line, "stepwise:") or // pytest --sw
        std.mem.startsWith(u8, line, "No tests found related to"); // jest -o
}

/// unittest's verdict parenthetical: "failures=1, errors=1, skipped=2".
/// Failures and errors executed; skipped tests are in "Ran N" but did not.
fn unittestOutcome(acc: *Acc, inner: []const u8) void {
    var bad: u32 = 0;
    var skipped: u32 = 0;
    var parts = std.mem.tokenizeSequence(u8, inner, ", ");
    while (parts.next()) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
        const n = std.fmt.parseInt(u32, part[eq + 1 ..], 10) catch continue;
        const key = part[0..eq];
        if (oneOf(key, &.{ "failures", "errors" })) bad +|= n else if (std.mem.eql(u8, key, "skipped")) skipped +|= n;
    }
    // "Ran N" counted every test as passed; move the failures over and drop
    // the skips.
    const moved = @min(bad, acc.passed);
    acc.passed -= moved;
    acc.failed +|= moved;
    acc.passed -|= skipped;
}

fn scanLine(acc: *Acc, raw: []const u8) void {
    var buf: [512]u8 = undefined;
    const vis = visible(&buf, raw) orelse return;

    // node:test and TAP reporters: "# pass 5" / "# fail 0" (spec: "ℹ pass 5").
    // The run's summary starts in column 0; an indented copy belongs to a
    // nested subtest and is already inside the top-level count.
    const info: ?[]const u8 = if (std.mem.startsWith(u8, vis, "# "))
        vis[2..]
    else if (std.mem.startsWith(u8, vis, "\xe2\x84\xb9 "))
        vis[4..]
    else
        null;
    if (info) |s| {
        if (std.mem.startsWith(u8, s, "pass ")) if (numberAfter(s, 5)) |n| return acc.add(n, 0);
        if (std.mem.startsWith(u8, s, "fail ")) if (numberAfter(s, 5)) |n| return acc.add(0, n);
        return;
    }

    const line = std.mem.trim(u8, vis, " \t");
    if (line.len == 0) return;
    if (saysSubset(line)) {
        acc.partial = true;
        return;
    }
    if (saysNone(line)) {
        acc.said_none = true;
        return;
    }

    // go test: a package line carries no count unless -v printed the cases.
    if (std.mem.startsWith(u8, line, "=== RUN")) {
        acc.go_verbose = true;
        return;
    }
    if (std.mem.startsWith(u8, line, "--- PASS:") or std.mem.startsWith(u8, line, "--- FAIL:")) {
        acc.go_counted = true;
        return if (line[4] == 'P') acc.add(1, 0) else acc.add(0, 1);
    }
    if (std.mem.startsWith(u8, line, "ok  \t") or std.mem.startsWith(u8, line, "ok \t")) {
        acc.uncounted = true;
        return;
    }

    // unittest: "Ran 5 tests in 0.001s", then "OK (skipped=1)" or
    // "FAILED (failures=1, errors=1)".
    if (std.mem.startsWith(u8, line, "Ran ")) {
        const n = numberAfter(line, 4) orelse return;
        const rest = std.mem.trimStart(u8, line[4..], "0123456789");
        if (std.mem.startsWith(u8, rest, " test") and std.mem.indexOf(u8, rest, " in ") != null) {
            acc.unittest_ran = true;
            acc.add(n, 0);
        }
        return;
    }
    if (acc.unittest_ran and line[line.len - 1] == ')') {
        const open = if (std.mem.startsWith(u8, line, "OK (")) "OK (".len else if (std.mem.startsWith(u8, line, "FAILED (")) "FAILED (".len else 0;
        if (open > 0) return unittestOutcome(acc, line[open .. line.len - 1]);
    }

    // zig build: "Build Summary: 5/5 steps succeeded; 10/12 tests passed (2
    // skipped)". A cached test step contributes no tests at all, so the count
    // can be short of the suite even when every test passed.
    if (std.mem.startsWith(u8, line, "Build Summary:")) {
        acc.partial = true;
        const at = std.mem.indexOf(u8, line, " tests passed") orelse return;
        const total = numberBefore(line, at) orelse return;
        var start = at;
        while (start > 0 and std.ascii.isDigit(line[start - 1])) start -= 1;
        if (start == 0 or line[start - 1] != '/') return;
        const passed = @min(numberBefore(line, start - 1) orelse return, total);
        const skipped = countBefore(line[at..], "skipped") orelse 0;
        return acc.add(passed, total - passed -| skipped);
    }
    // zig's own test runner: "All 12 tests passed." (the mixed form is a
    // count line, below).
    if (std.mem.startsWith(u8, line, "All ") and std.mem.endsWith(u8, line, " tests passed.")) {
        if (numberAfter(line, 4)) |n| return acc.add(n, 0);
        return;
    }

    // Lines anchored to one runner's own summary prefix.
    const anchored: ?[]const u8 = blk: {
        // cargo: "test result: ok. 5 passed; 0 failed; 1 ignored; ..."
        if (std.mem.startsWith(u8, line, "test result: ok.") or std.mem.startsWith(u8, line, "test result: FAILED.")) break :blk line;
        // nextest: "Summary [   0.01s] 5 tests run: 4 passed, 1 failed, 0 skipped"
        if (std.mem.startsWith(u8, line, "Summary [")) if (std.mem.indexOf(u8, line, " run:")) |i| break :blk line[i..];
        // jest: "Tests:       1 failed, 3 passed, 4 total"
        if (std.mem.startsWith(u8, line, "Tests:")) {
            const rest = std.mem.trimStart(u8, line[6..], " ");
            if (rest.len > 0 and std.ascii.isDigit(rest[0]) and std.mem.endsWith(u8, rest, " total")) break :blk rest;
        }
        // vitest: "Tests  1 failed | 2 passed (3)"
        if (std.mem.startsWith(u8, line, "Tests ")) {
            const rest = std.mem.trimStart(u8, line[6..], " ");
            if (rest.len > 0 and std.ascii.isDigit(rest[0]) and rest[rest.len - 1] == ')') break :blk rest;
        }
        break :blk null;
    };
    if (anchored) |s| return acc.add(countBefore(s, "passed") orelse 0, countBefore(s, "failed") orelse 0);

    // mocha's failure list: `  1) "after all" hook in "{root}":` (the title
    // line ends in a colon there; the progress line above it does not).
    if (line[line.len - 1] == ':') {
        var s = line;
        var d: usize = 0;
        while (d < s.len and std.ascii.isDigit(s[d])) d += 1;
        if (d > 0 and std.mem.startsWith(u8, s[d..], ") ")) s = s[d + 2 ..];
        if (std.mem.startsWith(u8, s, "\"after each\" hook") or std.mem.startsWith(u8, s, "\"after all\" hook") or
            std.mem.startsWith(u8, s, "Uncaught error outside test suite"))
        {
            acc.not_tests +|= 1;
            return;
        }
    }

    const c = countLine(line) orelse return;
    // A bare count line has no runner's name on it, so a failing test that
    // prints one ("4 passed", from a test of some tool's own summary) reads
    // exactly like the runner's. One summary carries each kind of count once;
    // a kind seen twice means the total cannot be told from the noise, and
    // the tally is no longer a count of the suite.
    if (c.kinds & acc.count_kinds != 0) acc.partial = true;
    acc.count_kinds |= c.kinds;
    // rspec and minitest name a total and the failures within it.
    if (c.total) |total| if (c.bad) |bad_raw| {
        const bad = @min(bad_raw, total);
        return acc.add(total - bad -| c.skipped, bad);
    };
    // A lone "0 failed" is not a tally: plenty of non-test tools print it on
    // success, and reading it as "zero tests ran" would refuse a real green.
    if (c.passed != null or c.failed > 0) acc.add(c.passed orelse 0, c.failed);
}

fn scan(acc: *Acc, out: []const u8) void {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| scanLine(acc, line);
}

/// The executed-test tally a runner reported across both streams, or null
/// when nothing recognisable was printed. Per-binary and per-package summary
/// lines are summed (`cargo test` prints one per test binary).
pub fn parse(stdout: []const u8, stderr: []const u8) ?Tally {
    var acc: Acc = .{};
    scan(&acc, stdout);
    scan(&acc, stderr);
    if (acc.counted) return .{
        .passed = acc.passed,
        .failed = acc.failed -| acc.not_tests,
        // go's `ok <pkg>` line and its `--- FAIL` lines are a full count only
        // under -v, which prints `=== RUN` and a result line for every test.
        .complete = !acc.partial and (acc.go_verbose or !(acc.uncounted or acc.go_counted)),
    };
    // Tests ran without a count, or only a subset ran: unknown, so the gate
    // stays out of the way.
    if (acc.uncounted or acc.partial) return null;
    if (acc.said_none) return .{};
    return null;
}

/// `parse` over a capture that may have been cut at its byte cap. The cap
/// keeps the head, so a cut capture can only under-count: whatever it shows
/// is marked incomplete and never refuses a green.
pub fn parseCapture(stdout: []const u8, stderr: []const u8, truncated: bool) ?Tally {
    var t = parse(stdout, stderr) orelse return null;
    if (truncated) t.complete = false;
    return t;
}

test {
    _ = @import("eval_tally_tests.zig");
    _ = @import("eval_tally_fixture_test.zig");
}
