//! TuiSink's terminal half of tool execution (#422 slice 1c). Only the root
//! writer remembers announcements, groups results and draws tool notices.
//! Engine policy and wire events stay at their respective boundaries.

const std = @import("std");
const Io = std.Io;

const main_mod = @import("main.zig");
const repl = @import("repl.zig");
const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const agent_output = @import("agent_output.zig");
const sayText = agent_output.sayText;
const util = @import("util.zig"); // tests only: repeatBytes for the two cap cases

const ansi = @import("ansi.zig");
const style = &ansi.style;

const engine_events = @import("engine_events.zig");
const ToolInvocation = engine_events.ToolInvocation;
const ToolOutcome = engine_events.ToolOutcome;
const BatchOutcome = engine_events.BatchOutcome;
const label = @import("agent_tool_label.zig");
const disclosure = @import("line_repl_disclosure.zig");
const grouped = @import("tool_group_render.zig");
var group: grouped.Group = .{};

/// How many sibling tools are still outstanding in the current parallel batch.
/// 0 = sequential (no tree). The layout, not a "↯ N in parallel" line, is
/// what shows fan-out (variation 4).
var batch_left: usize = 0;

fn treePrefix() []const u8 {
    if (batch_left == 0) return "  ";
    const last = batch_left == 1;
    batch_left -= 1;
    return if (last) "  └─ " else "  ├─ ";
}

/// Remember the call so the ✓ line can say `test` / `edit` instead of `bash`.
/// Default session is result-only — announce lines doubled the visual weight.
pub fn toolUseLine(a: *Agent, t: ToolInvocation) void {
    const w = a.out orelse return;
    group.flush(w);
    if (t.arg_streamed and !t.ask_user) return;
    var vbuf: [16]u8 = undefined;
    var dbuf: [128]u8 = undefined;
    const v = label.verb(t.name, t.input, &vbuf);
    const d = label.detail(t, &dbuf);
    label.remember(t, v, d);
}

/// Same family of transport death already named this turn. The transcript
/// says it once; later rows are inspectable in /debug, not conversational.
var infra_fam: []const u8 = "";
var infra_count: usize = 0;

pub fn resetInfra() void {
    label.resetPending();
    batch_left = 0;
    group = .{};
    clearInfra();
}

fn clearInfra() void {
    infra_fam = "";
    infra_count = 0;
}

/// Live bash bytes belong in /debug (and the TUI fold), not the line REPL.
pub fn liveOutput(a: *Agent, text: []const u8) void {
    if (!repl.g_debug) return;
    const w = a.out orelse return;
    group.flush(w);
    w.writeAll(text) catch return;
    w.flush() catch return;
}

/// Preserve the individual row for any exceptional outcome, including a
/// spill (#440), and flush earlier siblings before notices or hidden rows.
pub fn toolResultLine(a: *Agent, r: ToolOutcome) void {
    const w = a.out orelse return;
    const call = label.take(r.id, r.name) orelse label.Remembered{ .verb = r.name, .detail = "", .group = null, .more = false };
    if ((r.meta and !r.ask_user) or label.skipLineRepl(r.name)) return group.flush(w);
    const all = std.mem.trim(u8, r.text, " \t\r\n");
    if (r.is_error) {
        if (label.infraFamily(r.name, all)) |fam| {
            group.flush(w);
            _ = treePrefix();
            infra_count += 1;
            if (infra_fam.len > 0 and std.mem.eql(u8, infra_fam, fam)) return;
            infra_fam = fam;
            w.print("  {s}! {s} unavailable{s}\n", .{ style.yellow, fam, style.reset }) catch return;
            w.flush() catch return;
            return;
        }
    }
    var pbuf: [48]u8 = undefined;
    const preview = grouped.preview(r.name, all, &pbuf);
    var tbuf: [24]u8 = undefined;
    const timing = if (main_mod.show_timing and r.ms > 0)
        (std.fmt.bufPrint(&tbuf, " ({d}ms)", .{r.ms}) catch "")
    else
        "";
    const routine = call.group != null and !main_mod.unattended and !main_mod.json_mode and !repl.g_debug and !main_mod.show_timing and
        !r.is_error and !r.cancelled and r.images.len == 0 and r.run_task == null and !preview.spilled and !label.failedEnvelope(all);
    group.present(a.io, w, .{
        .prefix = treePrefix(),
        .mark = if (r.cancelled) "⊘" else if (r.is_error) "✗" else "✓",
        .color = if (r.cancelled) style.yellow else if (r.is_error) style.red else style.green,
        .verb = call.verb,
        .detail = call.detail,
        .shown = label.usefulPreview(r.name, call.detail, preview.text),
        .clipped = preview.clipped,
        .timing = timing,
        .badge = preview.badge,
    }, all, if (routine) call.group else null, call.more);
}

/// Turn-start note when effort routing (effort_route.zig) moved a
/// lookup-shaped turn to low effort: the prompt line was drawn before the
/// prompt existed, so it still shows the session knob — this one dim line is
/// what the turn actually ran at. Normal mode only; debug and --json already
/// carry the truth (the request's thinking.effort / the event stream).
pub fn routedEffortLine(a: *Agent) void {
    if (main_mod.json_mode) return;
    if (repl.g_debug) return;
    const w = a.out orelse return;
    var buf: [80]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "  {s}⇣ lookup turn — routed to effort low for this turn{s}\n", .{ style.dim, style.reset }) catch return;
    w.writeAll(line) catch return;
    w.flush() catch return;
}

// The batch tallies fit a fixed slot with room to spare: the widest line is
// three usize decimals plus ~50 bytes of wording and two short style runs.
const notice_buf_bytes: usize = 192;

pub fn parallelBatchStarted(a: *Agent, count: usize) void {
    group.flush(a.out orelse return);
    batch_left = if (count >= 2) count else 0;
}

pub fn parallelBatchFinished(a: *Agent, o: BatchOutcome) void {
    group.flush(a.out orelse return);
    batch_left = 0;
    const infra_only = infra_count > 0 and o.failed == infra_count;
    clearInfra();
    if (infra_only or (o.failed == 0 and o.cancelled == 0)) return;
    var buf: [notice_buf_bytes]u8 = undefined;
    const line = if (o.cancelled == 0)
        std.fmt.bufPrint(&buf, "  {s}↯ {d} failed{s}\n", .{ style.dim, o.failed, style.reset })
    else if (o.failed == 0)
        std.fmt.bufPrint(&buf, "  {s}↯ {d} cancelled{s}\n", .{ style.dim, o.cancelled, style.reset })
    else
        std.fmt.bufPrint(&buf, "  {s}↯ {d} failed · {d} cancelled{s}\n", .{ style.dim, o.failed, o.cancelled, style.reset });
    sayText(a, line catch return);
}

/// #318: the checklist isn't settled, so the completion parks. The escapes are
/// the literal bytes the old call site spelled out (⏸, 🎯 below).
pub fn completionDeferred(a: *Agent) void {
    sayText(a, "\xe2\x8f\xb8 completion deferred \xe2\x80\x94 the standing goal's checklist isn't settled\n");
}

pub fn goalCompleted(a: *Agent) void {
    sayText(a, "\xf0\x9f\x8e\xaf standing goal complete\n");
}

/// Completion prose shares the answer renderer, including tables and tail flush.
pub fn toolTextLine(a: *Agent, text: []const u8) void {
    a.streamMarkdown(text);
    a.flushStreamTail();
    sayText(a, "\n");
}

fn testAgent(w: *Io.Writer) Agent {
    resetInfra();
    disclosure.reset(std.testing.io);
    return .{
        .gpa = std.testing.allocator,
        .arena = std.testing.allocator,
        .io = std.testing.io,
        .client = undefined,
        .provider = undefined,
        .messages = undefined,
        .sub = false,
        .label = "test",
        .out = w,
    };
}

test "announce is silent and the ✓ line uses the remembered verb" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    const saved_json = main_mod.json_mode;
    main_mod.json_mode = false;
    defer main_mod.json_mode = saved_json;
    label.resetPending();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);

    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"path\":\"fixture.txt\"}", .{});
    toolUseLine(&a, .{ .name = "read_file", .input = input });
    try std.testing.expectEqualStrings("", aw.writer.buffered());
    toolResultLine(&a, .{ .name = "read_file", .text = "line one\nline two\n", .is_error = false });
    try std.testing.expectEqualStrings("  ✓ read  fixture.txt  2 lines  ↵ raw\n", aw.writer.buffered());

    aw.clearRetainingCapacity();
    toolUseLine(&a, .{ .name = "attempt_completion", .input = input, .arg_streamed = true });
    try std.testing.expectEqualStrings("", aw.writer.buffered());
}

test "the result line marks success, failure and cancellation and previews one line" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    const saved_timing = main_mod.show_timing;
    main_mod.show_timing = false;
    defer main_mod.show_timing = saved_timing;
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);

    label.resetPending();
    toolResultLine(&a, .{ .name = "read_file", .text = "line one\nline two\n", .is_error = false });
    try std.testing.expectEqualStrings("  ✓ read_file  2 lines  ↵ raw\n", aw.writer.buffered());

    aw.clearRetainingCapacity();
    toolResultLine(&a, .{ .name = "bash", .text = "boom", .is_error = true });
    try std.testing.expectEqualStrings("  ✗ bash  boom\n", aw.writer.buffered());

    aw.clearRetainingCapacity();
    toolResultLine(&a, .{ .name = "bash", .text = "stopped", .is_error = true, .cancelled = true });
    try std.testing.expectEqualStrings("  ⊘ bash  stopped\n", aw.writer.buffered());

    // Meta tools draw their own UX; the ✓ line stays out of their way.
    aw.clearRetainingCapacity();
    toolResultLine(&a, .{ .name = "todo_write", .text = "todos", .is_error = false, .meta = true });
    try std.testing.expectEqualStrings("", aw.writer.buffered());

    // ADR 0021: skill load and spilled-result paging are not conversational.
    aw.clearRetainingCapacity();
    toolResultLine(&a, .{ .name = "skill", .text = "# skill: deploy (plugin)\n", .is_error = false });
    try std.testing.expectEqualStrings("", aw.writer.buffered());
    toolResultLine(&a, .{ .name = "read_tool_result", .text = "hit 1 at byte 17378:\n", .is_error = false });
    try std.testing.expectEqualStrings("", aw.writer.buffered());

    // Over the cap: exactly 100 bytes of the first line, then the ellipsis —
    // the literal the pre-#422 inline path spelled out, not result_preview_bytes.
    aw.clearRetainingCapacity();
    const long = util.repeatBytes("z", 250);
    toolResultLine(&a, .{ .name = "bash", .text = &long, .is_error = false });
    const rline = aw.writer.buffered();
    try std.testing.expect(std.mem.endsWith(u8, rline, "…  ↵ raw\n"));
    try std.testing.expectEqual(@as(usize, 100), rline.len - "  ✓ bash  ".len - "…  ↵ raw\n".len);

    aw.clearRetainingCapacity();
    main_mod.show_timing = true;
    toolResultLine(&a, .{ .name = "bash", .text = "ok", .is_error = false, .ms = 42 });
    try std.testing.expectEqualStrings("  ✓ bash (42ms)  ok\n", aw.writer.buffered());

    // A #440 handle spill badges its size; the marker text stays off the line.
    aw.clearRetainingCapacity();
    main_mod.show_timing = false;
    toolResultLine(&a, .{ .name = "bash", .text = "[tool result handle: 44690 bytes, JSON object — the COMPLETE result is at /tmp/h-0.txt. Slice what you need out of that file (read_file with start_line/end_line, a grep-style bash command, codedb) instead of re-running the tool (#440).]", .is_error = false });
    try std.testing.expectEqualStrings("  ✓ bash ⇢ 43.6 KiB handle  ↵ raw\n", aw.writer.buffered());

    // The no-handle truncation variant badges the loss instead.
    aw.clearRetainingCapacity();
    toolResultLine(&a, .{ .name = "bash", .text = "[tool result truncated to 16384 bytes: 90000 bytes total, JSON object. No handle could be written, so the rest is gone — narrow the command and run it again (#440).]", .is_error = false });
    try std.testing.expectEqualStrings("  ✓ bash ⇠ 87.9 KiB lost  ↵ raw\n", aw.writer.buffered());
}

test "the effort-routing note draws in normal mode and stays quiet in debug mode" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    const saved_json = main_mod.json_mode;
    main_mod.json_mode = false;
    defer main_mod.json_mode = saved_json;
    const saved_debug = repl.g_debug;
    repl.g_debug = false;
    defer repl.g_debug = saved_debug;
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);

    routedEffortLine(&a);
    try std.testing.expectEqualStrings("  ⇣ lookup turn — routed to effort low for this turn\n", aw.writer.buffered());
    aw.clearRetainingCapacity();
    repl.g_debug = true;
    routedEffortLine(&a);
    try std.testing.expectEqualStrings("", aw.writer.buffered());
}

test "batch tallies and meta notices render the old wording verbatim" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    const saved_json = main_mod.json_mode; // sayText's root gate reads it
    main_mod.json_mode = false;
    defer main_mod.json_mode = saved_json;
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);
    defer @import("agent_render.zig").deinitMarkdown(&a);

    parallelBatchStarted(&a, 3);
    try std.testing.expectEqualStrings("", aw.writer.buffered());
    label.resetPending();
    toolResultLine(&a, .{ .name = "read_file", .text = "a\nb\n", .is_error = false });
    try std.testing.expectEqualStrings("  ├─ ✓ read_file  2 lines  ↵ raw\n", aw.writer.buffered());
    aw.clearRetainingCapacity();
    toolResultLine(&a, .{ .name = "read_file", .text = "a\nb\n", .is_error = false });
    try std.testing.expectEqualStrings("  ├─ ✓ read_file  2 lines  ↵ raw\n", aw.writer.buffered());
    aw.clearRetainingCapacity();
    toolResultLine(&a, .{ .name = "read_file", .text = "a\nb\n", .is_error = false });
    try std.testing.expectEqualStrings("  └─ ✓ read_file  2 lines  ↵ raw\n", aw.writer.buffered());

    aw.clearRetainingCapacity();
    parallelBatchFinished(&a, .{ .done = 2, .failed = 0, .cancelled = 0 });
    try std.testing.expectEqualStrings("", aw.writer.buffered());

    aw.clearRetainingCapacity();
    parallelBatchFinished(&a, .{ .done = 2, .failed = 1, .cancelled = 0 });
    try std.testing.expectEqualStrings("  ↯ 1 failed\n", aw.writer.buffered());

    aw.clearRetainingCapacity();
    completionDeferred(&a);
    try std.testing.expectEqualStrings("⏸ completion deferred — the standing goal's checklist isn't settled\n", aw.writer.buffered());

    aw.clearRetainingCapacity();
    goalCompleted(&a);
    try std.testing.expectEqualStrings("🎯 standing goal complete\n", aw.writer.buffered());

    aw.clearRetainingCapacity();
    toolTextLine(&a, "completion recorded");
    try std.testing.expectEqualStrings("completion recorded\n", aw.writer.buffered());

    // Who may announce these is engine policy, not a drawing decision: the
    // `!self.sub` gates live at the emit sites (agent_tools.runTools /
    // handleMeta), so a subagent never produces the moment at all and this
    // file needs no read into the Agent to suppress it.
}

test "unknown tools pick a readable field instead of staying name-only" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    const saved_json = main_mod.json_mode;
    main_mod.json_mode = false;
    defer main_mod.json_mode = saved_json;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);

    label.resetPending();
    const q = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"query\":\"standing line\"}", .{});
    toolUseLine(&a, .{ .name = "mcp_search", .input = q });
    toolResultLine(&a, .{ .name = "mcp_search", .text = "4 matches", .is_error = false });
    try std.testing.expectEqualStrings("  ✓ search  standing line  4 matches\n", aw.writer.buffered());
}

test "edit_file one-liner includes a +N/-N delta" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    const saved_json = main_mod.json_mode;
    main_mod.json_mode = false;
    defer main_mod.json_mode = saved_json;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);

    const one = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(),
        \\{"path":"src/a.zig","old_string":"a\nb","new_string":"a\nb\nc"}
    , .{});
    label.resetPending();
    toolUseLine(&a, .{ .name = "edit_file", .input = one });
    toolResultLine(&a, .{ .name = "edit_file", .text = "applied 1 edit span(s) to src/a.zig (each verified)", .is_error = false });
    try std.testing.expectEqualStrings("  ✓ edit  src/a.zig · +3/-2  ↵ raw\n", aw.writer.buffered());
}

test "bash result prefers the last line of a multi-line run" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);

    toolResultLine(&a, .{
        .name = "bash",
        .text = "[1/3] a...\n[2/3] b...\nAll 1475 tests passed\n",
        .is_error = false,
    });
    try std.testing.expectEqualStrings("  ✓ bash  1475 passed  ↵ raw\n", aw.writer.buffered());
}

test "bash git log is a count, never the command" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"command\":\"git log --oneline v0.0.267..HEAD\"}", .{});
    toolUseLine(&a, .{ .name = "bash", .input = input });
    toolResultLine(&a, .{
        .name = "bash",
        .text = "d022479 feat(ui): cache\n8f75b5b fix(tui): chips\n4ba84b3 feat(models): seats\n",
        .is_error = false,
    });
    try std.testing.expectEqualStrings("  ✓ git  3 commits  ↵ raw\n", aw.writer.buffered());
}

test "repeated McpClosed collapses to one notice and skips the batch tally" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    const saved_json = main_mod.json_mode;
    main_mod.json_mode = false;
    defer main_mod.json_mode = saved_json;
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);

    parallelBatchStarted(&a, 3);
    toolResultLine(&a, .{ .name = "mcp__codedbpro__read", .text = "McpClosed", .is_error = true });
    toolResultLine(&a, .{ .name = "mcp__codedbpro__read", .text = "McpClosed", .is_error = true });
    toolResultLine(&a, .{ .name = "mcp__codedbpro__faster_search", .text = "McpClosed", .is_error = true });
    try std.testing.expectEqualStrings("  ! codedb unavailable\n", aw.writer.buffered());
    aw.clearRetainingCapacity();
    parallelBatchFinished(&a, .{ .done = 0, .failed = 3, .cancelled = 0 });
    try std.testing.expectEqualStrings("", aw.writer.buffered());
}

test "codedb JSON read is basename plus mode, not the envelope" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"file\":\"/Users/rachpradhan/codedb/docs/architecture.md\",\"mode\":\"section\"}", .{});
    toolUseLine(&a, .{ .name = "mcp__codedbpro__read", .input = input });
    toolResultLine(&a, .{
        .name = "mcp__codedbpro__read",
        .text = "{\"ok\":true,\"file\":\"/Users/rachpradhan/codedb/docs/architecture.md\",\"mode\":\"section\",\"content\":\"a\\nb\\nc\"}",
        .is_error = false,
    });
    try std.testing.expectEqualStrings("  ✓ read  architecture.md  3 lines  ↵ raw\n", aw.writer.buffered());
}

test "blank Enter reveals hidden tool results newest-first and terminal-safe" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);

    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"path\":\"fixture.txt\"}", .{});
    toolUseLine(&a, .{ .name = "read_file", .input = input });
    toolResultLine(&a, .{ .name = "read_file", .text = "line one\nline two", .is_error = false });
    toolResultLine(&a, .{ .name = "bash", .text = "\x1b[31mred\x1b[0m\nlast", .is_error = false });
    aw.clearRetainingCapacity();

    try std.testing.expect(!disclosure.handleInput(a.io, &aw.writer, "next task"));
    try std.testing.expectEqualStrings("", aw.writer.buffered());
    try std.testing.expect(disclosure.handleInput(a.io, &aw.writer, ""));
    try std.testing.expectEqualStrings(
        "  ┌ raw bash\n  │ red\n  │ last\n  └\n",
        aw.writer.buffered(),
    );

    aw.clearRetainingCapacity();
    try std.testing.expect(disclosure.handleInput(a.io, &aw.writer, ""));
    try std.testing.expectEqualStrings(
        "  ┌ raw read · fixture.txt\n  │ line one\n  │ line two\n  └\n",
        aw.writer.buffered(),
    );
    aw.clearRetainingCapacity();
    try std.testing.expect(disclosure.handleInput(a.io, &aw.writer, ""));
    try std.testing.expectEqualStrings("", aw.writer.buffered());
}

test "terminal tool groups: reads compact after batch finish and stay individually disclosable" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const w = &aw.writer;
    var a = testAgent(w);
    defer disclosure.reset(a.io);
    inline for (.{ "one", "two", "bad" }) |path| {
        const input = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"path\":\"src/" ++ path ++ "\"}", .{});
        toolUseLine(&a, .{ .id = path, .name = "read_file", .input = input });
    }
    // runExternal has already joined and tallied when runTools presents results.
    parallelBatchStarted(&a, 3);
    parallelBatchFinished(&a, .{ .done = 2, .failed = 1, .cancelled = 0 });
    aw.clearRetainingCapacity();
    toolResultLine(&a, .{ .id = "one", .name = "read_file", .text = "alpha", .is_error = false });
    toolResultLine(&a, .{ .id = "two", .name = "read_file", .text = "beta\ngamma", .is_error = false });
    toolResultLine(&a, .{ .id = "bad", .name = "read_file", .text = "missing", .is_error = true });
    try std.testing.expectEqualStrings("  ✓ 2 reads  one, two  ↵ raw\n  ✗ read  src/bad  missing\n", w.buffered());
    aw.clearRetainingCapacity();
    for (0..2) |_| try std.testing.expect(disclosure.handleInput(a.io, w, ""));
    try std.testing.expectEqualStrings("  ┌ raw read · src/two\n  │ beta\n  │ gamma\n  └\n  ┌ raw read · src/one\n  │ alpha\n  └\n", w.buffered());
}

test "terminal tool groups: shell, edits and cancellation break runs in place" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);
    defer disclosure.reset(a.io);
    const names = [_][]const u8{ "read_file", "read_file", "bash", "read_file", "read_file", "edit_file", "read_file", "read_file" };
    for (names) |name| toolUseLine(&a, .{ .name = name, .input = .null });
    for (names, 0..) |name, i| {
        toolResultLine(&a, .{ .name = name, .text = if (i == 4) "stop" else "ok", .is_error = false, .cancelled = i == 4 });
    }
    try std.testing.expectEqualStrings("  ✓ 2 reads  ↵ raw\n  ✓ run  ok\n  ✓ read  ok\n  ⊘ read  stop\n  ✓ edit  ok\n  ✓ 2 reads  ↵ raw\n", aw.writer.buffered());
}

test "terminal tool groups: debug keeps each preview and live shell output" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    const debug = repl.g_debug;
    repl.g_debug = true;
    defer repl.g_debug = debug;
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);
    for (0..2) |_| toolUseLine(&a, .{ .name = "read_file", .input = .null });
    toolResultLine(&a, .{ .name = "read_file", .text = "first", .is_error = false });
    liveOutput(&a, "shell bytes\n");
    toolResultLine(&a, .{ .name = "read_file", .text = "last", .is_error = false });
    try std.testing.expectEqualStrings("  ✓ read  first\nshell bytes\n  ✓ read  last\n", aw.writer.buffered());
}

test "terminal tool groups: narrow summaries reserve disclosure before wide or unsafe samples" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const names = &.{ "src/界", "bad\x1b[2J" };
    try grouped.summary(&aw.writer, 22, "  ", .reads, 2, names, true);
    try grouped.summary(&aw.writer, 23, "  ", .reads, 2, names, true);
    try grouped.summary(&aw.writer, 12, "  ", .reads, 2, names, true);
    try grouped.summary(&aw.writer, 80, "  ", .reads, 2, names, true);
    try std.testing.expectEqualStrings("  ✓ 2 reads  ↵ raw\n  ✓ 2 reads  界  ↵ raw\n2 reads ↵\n  ✓ 2 reads  界 +1  ↵ raw\n", aw.writer.buffered());
}

test "ask_user keeps a named row after streamed arguments" {
    const saved = ansi.style;
    ansi.style = .{};
    defer ansi.style = saved;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var a = testAgent(&aw.writer);
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"question\":\"Which one?\"}", .{});
    toolUseLine(&a, .{ .name = "ask_user", .input = input, .ask_user = true, .arg_streamed = true });
    try std.testing.expectEqualStrings("", aw.writer.buffered());
    toolResultLine(&a, .{ .name = "ask_user", .text = "yes", .is_error = false, .meta = true, .ask_user = true });
    try std.testing.expectEqualStrings("  ✓ ask  Which one?  yes\n", aw.writer.buffered());
}
