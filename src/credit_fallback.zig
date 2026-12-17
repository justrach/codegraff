//! A workspace fallback allowlist permits routing, not a new API bill. This
//! gate runs only after the ordinary eligibility and candidate selection.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const Provider = @import("provider.zig").Provider;
const main = @import("main.zig");
const costFor = @import("cost_classification.zig").costFor;
const interrupted = @import("agent_interrupt.zig").turnInterrupted;
const acp_ask = @import("acp_ask.zig");
const acp_elicit = @import("acp_elicit.zig");
const pickers = @import("pickers.zig");
const tty = @import("term.zig").tty;

pub fn allow(root: *Agent, next: Provider, err: anyerror, detail: []const u8) bool {
    if (costFor(root.provider.id, root.provider.source) != .credits or costFor(next.id, next.source) != .api) return true;
    // Older transports report quota failures as ApiError with a text marker.
    if (err != error.ProviderQuotaExceeded and !(err == error.ApiError and @import("agent_request_quota.zig").isQuotaExceeded(detail))) return true;
    if ((confirm(root, next) catch false) and !interrupted(root)) return true;

    // Keep the provider error, including structured details and exit status.
    // Current diagnostics already offer /model; older bare errors may not.
    if (std.mem.indexOf(u8, detail, "/model") == null)
        root.last_api_error = std.fmt.allocPrint(root.arena, "{s}\nNo switch made. Use /model to choose another model.", .{detail}) catch detail;
    return false;
}

const stay = "Stay on Codegraff";
const switch_api = "Use metered API";

fn safeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 160) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "-_.:/@+", ch) == null) return false;
    return true;
}

fn confirm(root: *Agent, next: Provider) !bool {
    const out = root.out orelse return false;
    if (root.sub or root.stream_quiet or @import("ask_user.zig").g_no_human or interrupted(root)) return false;
    // A catalog or workspace router can supply the names. Never render control
    // sequences, another question, or any part of a provider error as consent.
    if (!safeName(next.id) or !safeName(next.model)) return false;
    const question = try std.fmt.allocPrint(root.arena, "Codegraff credits or key allowance exhausted. Switch to {s} via {s} and retry? Your API key will be billed separately for this session.", .{ next.model, next.id });
    if (main.json_mode) return askAcp(root, question);

    const in = root.in orelse return false;
    if (main.unattended or !try std.Io.File.stdin().isTty(root.io) or !try std.Io.File.stdout().isTty(root.io)) return false;
    if (!tty.isForeground() or tty.pollPrompt(in, 0)) return false;
    @import("turn_lifecycle.zig").phase(root, .approval);
    return pickers.listPicker(root, root.arena, out, question, &.{
        .{ .name = stay, .desc = "Stop here; choose another model with /model" },
        .{ .name = switch_api, .desc = "Retry and switch for this session" },
    }) == 1;
}

// Use the ask_user bridge without dispatching a tool or recording payment
// consent as a user instruction. Raw --json and non-asking clients never wait.
fn askAcp(root: *Agent, question: []const u8) !bool {
    const inbox = root.steer_inbox orelse return false;
    if (root.in != null or acp_elicit.mode == .none or inbox.eof.load(.acquire)) return false;
    // Legacy session/answer can arrive before wait() and has no call id. Bind
    // the affirmative choice to this prompt, never a queued "yes" or index.
    var nonce: [4]u8 = undefined;
    root.io.random(&nonce);
    const token = std.fmt.bytesToHex(nonce, .lower);
    const id = try std.fmt.allocPrint(root.arena, "credit-fallback-{s}", .{token});
    const approve = try std.fmt.allocPrint(root.arena, switch_api ++ " ({s})", .{token});
    var options = std.json.Array.init(root.arena);
    try options.append(.{ .string = stay });
    try options.append(.{ .string = approve });
    var input: std.json.ObjectMap = .empty;
    try input.put(root.arena, "question", .{ .string = question });
    try input.put(root.arena, "options", .{ .array = options });
    var guard = try root.io.concurrent(watchPrompt, .{inbox});
    defer guard.cancel(root.io);
    defer acp_elicit.finish();
    @import("turn_lifecycle.zig").phase(root, .approval);
    {
        main.g_gui_mu.lockUncancelable(root.io);
        defer main.g_gui_mu.unlock(root.io);
        try root.emitAskUser(id, question, .{ .object = input });
    }
    const reply = try acp_ask.wait(root.arena);
    return !inbox.eof.load(.acquire) and reply.outcome == .answered and std.mem.eql(u8, reply.text, approve);
}

// EOF alone does not wake ask_user. Also bound the wait for a client that
// advertised questions but never showed this one. Never queue a stale cancel.
fn watchPrompt(inbox: *@import("acp_inbox.zig").Inbox) void {
    const deadline = std.Io.Timestamp.now(inbox.io, .awake).toMilliseconds() + 120_000;
    while (true) {
        inbox.io.sleep(.fromMilliseconds(200), .awake) catch return;
        if (inbox.eof.load(.acquire) or std.Io.Timestamp.now(inbox.io, .awake).toMilliseconds() >= deadline)
            acp_ask.cancelIfWaiting();
    }
}
