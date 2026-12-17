//! Per-agent evidence and progress, independent of the transcript. This is an
//! advisory, not a completion gate. Only Summary is suitable for export: never
//! journal State (it includes local equality keys derived from tool output).
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const tools = @import("tools.zig");
const control = @import("agent_eval_control.zig");
const goals = @import("goal_verify.zig");
const repeat = @import("tool_repeat.zig");
const shell = @import("shell_tool.zig");
const eq = std.mem.eql;

pub const Progress = enum { none, new_context, edit, eval_pass };
pub const Verdict = enum { none, passed, failed };
pub const Freshness = enum { unconfigured, missing, current, stale };
pub const Verification = enum { unverified, blocked, verified };
pub const Problem = enum { none, repeated_failure, alternating_failures, no_progress };
pub const Intervention = enum { none, refresh_source, narrow_search, isolate_command, repair, run_eval, resolve_checks, change_approach, report_blocker };

/// Batch ordinals are one-based and scoped to this turn; zero means unseen.
/// `invalidated_at` includes *possible* mutations, not a count of edits.
/// `verdict` describes the last configured eval even after it goes stale.
pub const Summary = struct {
    batches: u32 = 0,
    failures: u32 = 0,
    edits: u32 = 0,
    edit_at: u32 = 0,
    invalidated_at: u32 = 0,
    eval_at: u32 = 0,
    verdict: Verdict = .none,
    freshness: Freshness = .unconfigured,
    verification: Verification = .unverified,
    open_items: u32 = 0,
    progress: Progress = .none,
    progress_at: u32 = 0,
    stalled: u16 = 0,
    problem: Problem = .none,
    intervention: Intervention = .none,
    notices: u8 = 0,
};

const Domain = enum { source, edit, command, eval, completion, other };
const max_notices = 4;

pub const State = struct {
    snapshot: Summary = .{},
    // Fixed-size, owned, local-only. No retained slices into past tool batches.
    context: [16]u64 = @splat(0),
    next: u4 = 0,
    errors: [4]u64 = @splat(0),
    failed_batches: u16 = 0,
    warned_at: u16 = 0,
    pending: bool = false,
    generation: u32 = 0,
    recovered: bool = false,
    // Per-turn discovery budget. A delivered suggestion consumes the rest.
    // Like pending, this is never exported as evidence or restored as proof.
    project_probes_left: u8 = 4,
    gaps: @import("history_wire.zig").Gaps = .{},

    pub fn summary(s: *const State) Summary {
        return s.snapshot;
    }

    // Fail safe if a caller serializes the state rather than the receipt.
    pub fn jsonStringify(s: *const State, writer: anytype) !void {
        try writer.write(s.summary());
    }

    /// Recovered observations are historical, not proof about this checkout.
    /// Never restore prompt delivery flags, input hashes, or a passing gate.
    pub fn restore(s: *State, history: Summary) void {
        s.* = .{ .snapshot = history, .recovered = true };
        if (history.verdict != .none) s.snapshot.freshness = .stale;
        s.snapshot.verification = .unverified;
    }

    fn novel(s: *State, key: u64) bool {
        const k = key | 1;
        if (std.mem.indexOfScalar(u64, &s.context, k) != null) return false;
        s.context[s.next] = k;
        s.next +%= 1;
        return true;
    }

    fn advance(s: *State, progress: Progress) void {
        const r = &s.snapshot;
        r.progress = progress;
        r.progress_at = r.batches;
        r.stalled = 0;
        r.problem = .none;
        r.intervention = .none;
        s.failed_batches = 0;
        s.warned_at = 0;
        s.pending = false;
    }

    /// Count a wide parallel batch once, not once per failed sibling. Repeated
    /// reads of already-seen evidence do not erase alternating failure runs.
    fn stall(s: *State, failure: ?u64, domain: Domain) void {
        const r = &s.snapshot;
        r.stalled +|= 1;
        if (failure) |key| {
            s.errors = .{ s.errors[1], s.errors[2], s.errors[3], key };
            s.failed_batches +|= 1;
        }
        const e = s.errors;
        if (r.notices >= max_notices or r.intervention == .report_blocker) return;
        if (s.warned_at != 0) {
            // One escalation per episode. tool_repeat owns identical-batch stops.
            if (r.stalled -| s.warned_at < 4) return;
            r.intervention = .report_blocker;
        } else {
            r.problem = if (s.failed_batches >= 3 and e[1] == e[2] and e[2] == e[3])
                .repeated_failure
            else if (s.failed_batches >= 4 and e[0] == e[2] and e[1] == e[3])
                .alternating_failures
            else if (r.stalled >= 6)
                .no_progress
            else
                return;
            r.intervention = recommend(domain, r.*);
        }
        s.warned_at = r.stalled;
        s.pending = true;
        r.notices += 1;
    }
};

/// Call before tool_repeat.reset() at a real turn boundary. A worker re-ask
/// continues the same history. Pauses and compaction are NOT new turns.
pub fn beginTurn(self: *Agent) void {
    if (!self.tool_repeat.carry and !self.health.recovered) self.health = .{ .gaps = self.health.gaps };
    self.health.generation = self.history_rewrites;
}

pub fn summary(self: *const Agent) Summary {
    return self.health.summary();
}

fn classify(call: tools.ToolCall) Domain {
    const n = call.name;
    if (eq(u8, n, "read_file") or eq(u8, n, "codedb")) return .source;
    if (eq(u8, n, "edit_file") or eq(u8, n, "write_file")) return .edit;
    if (shell.isFamily(n)) return .command;
    if (eq(u8, n, "eval")) return .eval;
    if (eq(u8, n, "attempt_completion")) return .completion;
    return .other;
}

fn recommend(domain: Domain, r: Summary) Intervention {
    return switch (domain) {
        .source => .narrow_search,
        .edit => .refresh_source,
        .command => .isolate_command,
        .eval => if (r.freshness == .current and r.verdict == .failed) .repair else .isolate_command,
        .completion => if (r.freshness == .current and r.verdict == .failed)
            .repair
        else if (r.freshness == .missing or r.freshness == .stale)
            .run_eval
        else if (r.open_items != 0)
            .resolve_checks
        else
            .change_approach,
        .other => .change_approach,
    };
}

// Group reworded calls by what actually failed, ignoring changing line numbers,
// job IDs and timings. Never store the error message, even in private State.
fn failureKey(domain: Domain, result: tools.ExecResult) u64 {
    if (domain == .eval) return 1; // the verifier's iteration number always changes
    var prefix: [256]u8 = undefined;
    var n: usize = 0;
    var digit = false;
    for (result.text[0..@min(result.text.len, prefix.len)]) |c| {
        if (std.ascii.isDigit(c)) {
            if (digit) continue;
            prefix[n] = '#';
            digit = true;
        } else {
            prefix[n] = c;
            digit = false;
        }
        n += 1;
    }
    return std.hash.Wyhash.hash(@backingInt(domain), prefix[0..n]);
}

/// Re-evaluate the completion gates without changing stored health or running a check.
pub fn current(self: *const Agent) Summary {
    var r = summary(self);
    reconcile(self, &r);
    return r;
}

fn reconcile(self: *const Agent, r: *Summary) void {
    r.open_items = std.math.cast(u32, goals.unresolvedCount(self)) orelse std.math.maxInt(u32);
    // taskVerified is deliberately vacuous for ordinary chat. It can veto a
    // receipt (including cancelled verification items), never mint one.
    const eligible = goals.taskVerified(self);
    if (r.verdict == .none) {
        r.freshness = if (self.eval_cmd == null) .unconfigured else .missing;
    } else if (self.eval_cmd == null or (r.verdict == .passed and (!self.eval_verified or self.eval_repair_pending)) or
        (r.verdict == .failed and !self.eval_repair_pending))
    {
        r.freshness = .stale;
    }
    r.verification = if (!eligible) .blocked else if (r.freshness == .current and r.verdict == .passed) .verified else .unverified;
}

/// Observe raw results once after dispatch, before any model-only notice is
/// appended. Progress can be new information; positive proof can only be an
/// observed terminal configured eval, with the same semantics as completion.
pub fn observe(self: *Agent, calls: []const tools.ToolCall, results: []const tools.ExecResult) void {
    if (calls.len == 0 or calls.len != results.len) return;
    const s = &self.health;
    const r = &s.snapshot;
    if (r.batches == 0) s.generation = self.history_rewrites;
    r.batches +|= 1;
    var progress: Progress = .none;
    var failure: ?u64 = null;
    var domain: Domain = .other;
    var repeated_context = false;
    const verifier = control.evalCallIndex(calls);
    for (calls, results, 0..) |call, result, i| {
        const d = classify(call);
        // runTools rejects all siblings of the verifier without executing them.
        const rejected = if (verifier) |v| i != v else false;
        if (!rejected and control.toolInvalidatesEval(call) and (!result.is_error or (!self.eval_verified and !self.eval_repair_pending))) {
            r.invalidated_at = r.batches;
            if (r.verdict != .none) r.freshness = .stale;
        }
        if (result.cancelled or result.pending) continue;
        var failed = result.is_error;
        if (d == .eval and !rejected and self.eval_cmd != null and !result.is_error) {
            // Even a RED score has is_error=false. Do not parse the score or
            // use process success: judge, exit and target are already combined.
            const passed = self.eval_verified and !self.eval_repair_pending;
            failed = !passed;
            if (passed or self.eval_repair_pending) {
                if (passed and (r.freshness != .current or r.verdict != .passed)) progress = .eval_pass;
                r.verdict = if (passed) .passed else .failed;
                r.eval_at = r.batches;
                r.freshness = .current;
            }
        }
        if (failed) {
            r.failures +|= 1;
            if (failure == null or d == .eval) {
                failure = failureKey(d, result);
                domain = d;
            }
            continue;
        }
        if (d == .edit) {
            r.edits +|= 1;
            r.edit_at = r.batches;
            progress = .edit;
        } else if (d == .source or d == .command) {
            // Same exclusions as the identical-batch guard for polls and quiet
            // successes. Neither a successful shell nor a new read is proof.
            const fp = repeat.resultFingerprint(&.{call.name}, &.{result}) orelse continue;
            if (s.novel(fp)) {
                if (progress == .none) progress = .new_context;
            } else {
                repeated_context = true;
                if (failure == null) domain = d;
            }
        }
    }
    reconcile(self, r);
    if (progress != .none) s.advance(progress) else if (failure != null or repeated_context) s.stall(failure, domain);
}

fn advice(action: Intervention) []const u8 {
    return switch (action) {
        .none => "",
        .refresh_source => "Re-read the exact target range, reconcile concurrent changes, then try a smaller edit.",
        .narrow_search => "Check the parent directory or symbol index once, then read only the missing range.",
        .isolate_command => "Inspect the first diagnostic and isolate one failing step; check its inputs before retrying.",
        .repair => "Locate the failed assertion, make one focused repair, then rerun eval alone.",
        .run_eval => "Run the configured eval alone after the final change, before attempting completion.",
        .resolve_checks => "Inspect the open verification items and finish the requested checks before completing.",
        .change_approach => "Check the prerequisite behind both attempts and use a different source of evidence.",
        .report_blocker => "Stop retrying this path. State what is known, what remains unverified and the smallest missing input.",
    };
}

/// After the pre-send compaction gate, before the next ordinary model request.
/// Pin one semantic reminder per rewrite, and deliver new interventions once.
/// No extra requests, transcript scans, private text, or synthetic human turns.
pub fn beforeRequest(self: *Agent) void {
    const s = &self.health;
    if (s.gaps.reads != 0 or s.gaps.effects != 0) {
        // A pre-dispatch crash may predate the very first health receipt.
        const arena = self.historyAlloc();
        const text = std.fmt.allocPrint(arena, "Internal recovery note, not a new request: {d} interrupted reads, {d} uncertain effects. Keep saved results. Refresh only needed reads. Inspect actual files, jobs or external state before any retry. If an effect cannot be reconciled, ask before repeating it. Recheck verification.", .{ s.gaps.reads, s.gaps.effects }) catch return;
        const note = @import("named_work.zig").userNudge(arena, self.provider.kind, text) catch return;
        self.messages.append(@import("session_wake.zig").mark(arena, note) catch return) catch return;
        s.gaps = .{};
    }
    if (s.snapshot.batches == 0) return;
    const rewritten = s.generation != self.history_rewrites or s.recovered;
    if (!s.pending and !rewritten) return;
    reconcile(self, &s.snapshot);
    const r = s.snapshot;
    const useful = r.problem != .none or r.edits != 0 or r.verdict != .none or r.open_items != 0;
    if (useful) {
        const why = switch (r.problem) {
            .none => "",
            .repeated_failure => " Same failure recurring. ",
            .alternating_failures => " Alternating failures without progress. ",
            .no_progress => " No new evidence or edit. ",
        };
        var buf: [512]u8 = undefined;
        const action = if (s.recovered) "Historical only; recheck against the current request and workspace." else advice(r.intervention);
        const text = std.fmt.bufPrint(&buf, "Internal reminder, not a new user request. Task state: {d} edits, {d} failures; last progress: {s}; eval: {s} ({s}); task: {s}; {d} open verification items. {s}{s}", .{
            r.edits, r.failures, @tagName(r.progress), @tagName(r.verdict), @tagName(r.freshness), @tagName(r.verification), r.open_items, why, action,
        }) catch return;
        const arena = self.historyAlloc();
        const note = @import("named_work.zig").userNudge(arena, self.provider.kind, text) catch return;
        self.messages.append(@import("session_wake.zig").mark(arena, note) catch return) catch return;
    }
    s.generation = self.history_rewrites;
    s.pending = false;
    s.recovered = false;
}

fn fixture(arena: std.mem.Allocator) Agent {
    return .{
        .gpa = std.testing.allocator,
        .arena = arena,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = "fixture", .kind = .openai, .url = "", .auth = .bearer, .api_key = "", .model = "fixture", .context = 8192 },
        .messages = .init(arena),
        .sub = false,
        .label = "fixture",
        .out = null,
    };
}

fn testCall(name: []const u8) tools.ToolCall {
    return .{ .name = name, .input = .{ .object = .empty }, .id = "private-id" };
}

fn step(agent: *Agent, name: []const u8, text: []const u8, failed: bool) void {
    observe(agent, &.{testCall(name)}, &.{.{ .text = text, .is_error = failed }});
}

const expect = std.testing.expect;
const equal = std.testing.expectEqual;

test "task health: shell and edit success are not verification; fresh eval is vetoed by checklist state" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var agent = fixture(a.allocator());
    step(&agent, "write_file", "created", false);
    step(&agent, "shell", "all tests passed", false);
    try expect(goals.taskVerified(&agent)); // vacuous, not a receipt
    try equal(.unverified, summary(&agent).verification);
    try equal(.unconfigured, summary(&agent).freshness);
    agent.eval_cmd = "check";
    step(&agent, "read_file", "proof", false);
    try equal(.missing, summary(&agent).freshness);
    try agent.todos.append(agent.arena, .{ .content = "verify acceptance", .status = "pending" });
    agent.eval_verified = true;
    step(&agent, "eval", "ok", false);
    try equal(.passed, summary(&agent).verdict);
    try equal(.blocked, summary(&agent).verification);
    try equal(1, summary(&agent).open_items);
    agent.todos.items[0].status = "cancelled";
    step(&agent, "todo_write", "ok", false);
    try equal(0, summary(&agent).open_items);
    try equal(.blocked, summary(&agent).verification);
    agent.todos.items[0].retired = true;
    step(&agent, "codedb", "symbols", false);
    try equal(.verified, summary(&agent).verification);
    try equal(.current, summary(&agent).freshness);
    agent.eval_verified = false;
    step(&agent, "edit_file", "replaced", false);
    const r = summary(&agent);
    try equal(.stale, r.freshness);
    try expect(r.verification != .verified);
    try equal(2, r.edits);
    try expect(r.edit_at == r.invalidated_at and r.edit_at > r.eval_at);
    step(&agent, "bash", "TARGET MET", false);
    try equal(.stale, summary(&agent).freshness);
}

test "task health: eval boundary excludes rejected siblings; red is a failure even with successful dispatch" {
    var agent = fixture(std.testing.allocator);
    agent.eval_cmd = "check";
    agent.eval_verified = true;
    const ok: tools.ExecResult = .{ .text = "ok", .is_error = false };
    const denied: tools.ExecResult = .{ .text = control.verifier_boundary, .is_error = true };
    observe(&agent, &.{ testCall("eval"), testCall("edit_file") }, &.{ ok, denied });
    try equal(.verified, summary(&agent).verification);
    try equal(0, summary(&agent).invalidated_at);
    try equal(0, summary(&agent).edits);
    agent.eval_verified = false;
    agent.eval_repair_pending = true;
    for (0..3) |_| step(&agent, "eval", "RED", false);
    const r = summary(&agent);
    try equal(.failed, r.verdict);
    try equal(.current, r.freshness);
    try equal(.blocked, r.verification);
    try equal(.repair, r.intervention);
    try equal(4, r.failures);
}

test "task health: pending, cancelled, polls and empty commands do not masquerade as progress or failure" {
    var agent = fixture(std.testing.allocator);
    agent.eval_cmd = "check";
    agent.eval_verified = true;
    const pending: tools.ExecResult = .{ .text = "private", .pending = true, .is_error = false };
    const cancelled: tools.ExecResult = .{ .text = "private", .cancelled = true, .is_error = true };
    for (0..8) |_| {
        observe(&agent, &.{testCall("eval")}, &.{pending});
        observe(&agent, &.{testCall("eval")}, &.{cancelled});
        step(&agent, "bash_output", "[job 2: running]", false);
        step(&agent, "bash", "(no output)", false);
    }
    const r = summary(&agent);
    try equal(0, r.failures);
    try equal(0, r.notices);
    try equal(0, r.stalled);
    try equal(.none, r.progress);
    try equal(.none, r.verdict);
    try equal(.unverified, r.verification);
}

test "task health: alternating failures, bounded escalation, progress and isolated workers" {
    var agent = fixture(std.testing.allocator);
    var other = fixture(std.testing.allocator);
    for (0..2) |_| {
        step(&agent, "shell", "failure A", true);
        step(&other, "read_file", "other worker", false);
        step(&agent, "edit_file", "failure B", true);
    }
    try equal(.alternating_failures, summary(&agent).problem);
    try equal(.refresh_source, summary(&agent).intervention);
    try equal(1, summary(&agent).notices);
    try equal(0, summary(&other).notices);
    for (0..20) |_| step(&agent, "edit_file", "failure B", true);
    try equal(.report_blocker, summary(&agent).intervention);
    try equal(2, summary(&agent).notices);
    step(&agent, "read_file", "new evidence", false);
    try equal(.none, summary(&agent).problem);
    try equal(0, summary(&agent).stalled);
    step(&agent, "shell", "missing at line 10", true);
    step(&agent, "read_file", "new evidence", false);
    step(&agent, "shell", "missing at line 111", true);
    step(&agent, "shell", "missing at line 2", true);
    try equal(.repeated_failure, summary(&agent).problem);
    try equal(.isolate_command, summary(&agent).intervention);
    step(&agent, "write_file", "created", false);
    try equal(.none, summary(&agent).intervention);
    for (0..8) |_| {
        for (0..4) |_| step(&agent, "read_file", "missing", true);
        step(&agent, "edit_file", "changed", false);
    }
    try equal(max_notices, summary(&agent).notices);
}

test "task health: repeated evidence stalls, a parallel batch counts once, only true turn boundaries reset" {
    var agent = fixture(std.testing.allocator);
    const err: tools.ExecResult = .{ .text = "missing", .is_error = true };
    observe(&agent, &@as([8]tools.ToolCall, @splat(testCall("read_file"))), &@as([8]tools.ExecResult, @splat(err)));
    try equal(1, summary(&agent).stalled);
    try equal(8, summary(&agent).failures);
    try equal(0, summary(&agent).notices);
    for (0..4) |_| {
        step(&agent, "read_file", "A", false);
        step(&agent, "read_file", "B", false);
    }
    try equal(.no_progress, summary(&agent).problem);
    try equal(.narrow_search, summary(&agent).intervention);
    agent.tool_repeat.carryOver();
    beginTurn(&agent);
    agent.tool_repeat.reset();
    try equal(.no_progress, summary(&agent).problem);
    beginTurn(&agent);
    try equal(Summary{}, summary(&agent));
}

test "task health: a gate rejection keeps a pass; shell, workers and workspace switches stale it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var agent = fixture(a.allocator());
    agent.eval_cmd = "check";
    agent.eval_verified = true;
    step(&agent, "eval", "ok", false);
    step(&agent, "edit_file", "permission denied", true);
    try equal(.verified, summary(&agent).verification);
    for ([_][]const u8{ "shell", "subagent", "rlm" }) |name| {
        step(&agent, name, "ok", false);
        try equal(.stale, summary(&agent).freshness);
        step(&agent, "eval", "ok", false);
        try equal(.verified, summary(&agent).verification);
    }
    var workspace = testCall("workspace");
    try workspace.input.object.put(agent.arena, "action", .{ .string = "use" });
    observe(&agent, &.{workspace}, &.{.{ .text = "ok", .is_error = false }});
    try equal(.stale, summary(&agent).freshness);
    for (0..3) |_| step(&agent, "attempt_completion", "stale", true);
    try equal(.run_eval, summary(&agent).intervention);
}

test "task health: recovery is one-shot even without an earlier batch receipt" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var agent = fixture(a.allocator());
    agent.health.gaps = .{ .reads = 1, .effects = 2 };
    beginTurn(&agent);
    beforeRequest(&agent);
    beforeRequest(&agent);
    try equal(1, agent.messages.items.len);
    const raw = try std.json.Stringify.valueAlloc(agent.arena, agent.messages.items[0], .{});
    try expect(std.mem.indexOf(u8, raw, "2 uncertain effects") != null);
    try expect(!agent.eval_verified);
}

test "task health: compact semantic notice across wires is one-shot, redacted and not human input" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    inline for (std.meta.tags(@import("provider.zig").Provider.Kind)) |kind| {
        var agent = fixture(a.allocator());
        agent.provider.kind = kind;
        step(&agent, "write_file", "private-filename", false);
        beforeRequest(&agent);
        try equal(0, agent.messages.items.len);
        for (0..3) |_| step(&agent, "edit_file", "private-failure", true);
        beforeRequest(&agent);
        beforeRequest(&agent);
        try equal(1, agent.messages.items.len);
        agent.messages.clearRetainingCapacity(); // simulate dropping the turn prefix
        agent.history_rewrites += 1;
        beforeRequest(&agent);
        beforeRequest(&agent);
        try equal(1, agent.messages.items.len);
        const note = agent.messages.items[0];
        try expect(@import("session_wake.zig").isNotice(note));
        try expect(@import("messages.zig").userPromptText(note) == null);
        const json = try std.json.Stringify.valueAlloc(agent.arena, note, .{});
        try expect(std.mem.indexOf(u8, json, "private-") == null);
        try expect(std.mem.indexOf(u8, json, "Re-read the exact target") != null);
    }
}

test "task health: summary contains only scalar counts and enums; restoring cannot revalidate a prior pass" {
    inline for (comptime std.meta.fieldNames(Summary)) |name| switch (@typeInfo(@FieldType(Summary, name))) {
        .int, .@"enum" => {},
        else => @compileError("unsafe summary: " ++ name),
    };
    try expect(@sizeOf(State) <= 256);
    var agent = fixture(std.testing.allocator);
    agent.eval_cmd = "private-command";
    agent.eval_verified = true;
    step(&agent, "eval", "private-result", false);
    const saved = summary(&agent);
    try equal(.verified, saved.verification);
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, saved, .{});
    defer std.testing.allocator.free(json);
    try expect(json.len < 512 and std.mem.indexOf(u8, json, "private-") == null);
    const safe = try std.json.Stringify.valueAlloc(std.testing.allocator, agent.health, .{});
    defer std.testing.allocator.free(safe);
    try std.testing.expectEqualStrings(json, safe);
    agent.health.restore(saved);
    beginTurn(&agent);
    step(&agent, "read_file", "public", false);
    try equal(.stale, summary(&agent).freshness);
    try equal(.unverified, summary(&agent).verification);
}
