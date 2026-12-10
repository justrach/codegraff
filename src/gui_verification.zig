//! GUI verification policy for root and child agents, independent of model,
//! client, and tool capability gates. The open shim is only defense in depth.
const std = @import("std");

pub const guidance =
    \\
    \\
    \\GUI verification must preserve the user's desktop. Default to headless,
    \\hidden non-activating fixtures or an isolated graphical session, with
    \\synthetic data and a disposable profile. A background shell job, open -g,
    \\or process-targeted input alone does not prevent an app activating itself
    \\or leaving visible windows. Inspect launch, window creation, reopen and
    \\later focus paths before running GUI helpers, including generated native
    \\examples. Do not copy activation calls (such as cx.activate(true)), show,
    \\focus, global mouse/keyboard injection or live-user state into a default
    \\verification helper. Reuse a source-compatible fixture/capture helper;
    \\finish typed root/entity mutations before rendering or dispatching callbacks
    \\that can re-enter that root. Arrange cleanup of owned windows/processes on
    \\success, failure and interruption; do not close the user's own apps.
    \\A request to test, capture a screenshot or verify a native UI is not consent
    \\to take desktop focus. If foreground semantics are essential, use an isolated
    \\graphical session or leave that coverage explicitly unverified. A bounded
    \\foreground diagnostic on the user's desktop requires explicit user opt-in;
    \\GRAFF_GUI_FOREGROUND=1 expresses an authorized launch, not permission the
    \\agent may grant itself. Respect a user app switch or pointer movement: stop
    \\foreground interaction rather than reactivating or reclaiming focus.
    \\Explicitly requested computer-use remains available within its authorized
    \\scope and tool permissions. For a local preview, identify the app surface
    \\first: use its documented launch, render or fixture command when that
    \\can produce the preview. A standalone native window is not a localhost
    \\web page. Use computer-use only when the requested result needs direct UI
    \\interaction and project tools cannot provide it. After denial, return to
    \\an available project fixture. Report the actual denial without inventing
    \\permission controls or substituting activation or global input.
    \\If the app started but computer-use cannot select it (for example, a
    \\standalone JavaFX process absent from the app inventory), report app
    \\selection as unavailable through that bridge and keep launch evidence
    \\separate. Use a project-owned snapshot fixture when available.
    \\Keep functional assertions separate from desktop-isolation evidence: only
    \\an OS-observed check in an isolated graphical session establishes preserved
    \\focus, cursor and cleanup; a mock launch test or screenshot does not.
    \\Report skipped native checks and abnormal helper exits as failed/unverified
    \\coverage, not a production-app crash or a pass; a successful retry does not
    \\erase an earlier crash or desktop side effect.
;

test "#832 #1334 #1610 GUI guidance survives root variants, subagents and absent local tools" {
    const prompts = @import("prompts.zig");
    for ([_][]const u8{
        prompts.main_system_prompt,
        prompts.main_system_prompt_strict,
        prompts.main_system_prompt_ultra_strict,
        prompts.sub_system_prompt,
    }) |prompt| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, prompt, guidance));
    // MCP-only agents can still drive a desktop: removing shell tools must not
    // remove this boundary, unlike shell-specific instructions. The full text
    // is checked with the root prompt trim opted out (GRAFF_PROMPT_TRIM=0);
    // the trimmed default is checked below.
    const trim = @import("prompt_trim.zig");
    const saved_trim = trim.enabled;
    defer trim.enabled = saved_trim;
    trim.enabled = false;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mcp_only = try prompts.composeBase(arena.allocator(), .{
        .local_tools = false,
        .subagents = false,
        .todos = false,
        .constraints = false,
    });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, mcp_only, guidance));
    const lean = try prompts.composeBase(arena.allocator(), .{
        .local_tools = true,
        .subagents = false,
        .todos = false,
        .constraints = false,
    });
    for ([_][]const u8{
        "use its documented launch, render or fixture command",
        "an available project fixture",
        "standalone JavaFX process absent from the app inventory",
        "selection as unavailable through that bridge",
    }) |clause| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lean, clause));
    // ADR 0403 default: every root variant, MCP-only included, carries the
    // stub with the hard rules instead; the full text arrives late
    // (prompt_trim_gui.zig). Subagents above keep the full text.
    trim.enabled = true;
    for ([_]prompts.Caps{ .{}, .{ .local_tools = false, .subagents = false, .todos = false, .constraints = false } }) |caps| {
        const trimmed = try prompts.composeBase(arena.allocator(), caps);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trimmed, trim.gui_stub));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trimmed, guidance));
    }
}
