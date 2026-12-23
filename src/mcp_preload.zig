//! Load the schemas of an MCP server the user names before the turn's first
//! request (ADR 0231). A message that says "the linear server" is going to call
//! it, and a deferred schema makes the model spend a whole round trip on
//! `load_tool_schemas` before the first call. The named server's deferred
//! tools load here, after the request path has joined the servers that
//! finished connecting, and `additional_tools.sync` announces them on the same
//! request. Servers the message does not name stay deferred, and one whose
//! schemas exceed `budget_bytes` waits for an explicit load, so naming a large
//! server in passing does not put all of its schemas in front of the model.
//! Loading a schema grants nothing: every call still goes through the gate.
//! A message that asks for subagents loads the folded `subagent` and
//! `agent_output` natives the same way, and one that asks for a web page loads
//! `web_qa` and `skill` with the note a page worker gets (ADR 0422).

const std = @import("std");
const Agent = @import("agent.zig").Agent;
const mcp = @import("mcp.zig");
const gate = @import("mcp_schema_gate.zig");

/// Total description + schema bytes a named server may load without asking.
pub const budget_bytes: usize = 16 * 1024;

/// On the root's first request of a turn, load every deferred tool of each
/// server the latest user message names. True when anything loaded, so the
/// caller rebuilds the catalog as it does when a server joins.
pub fn namedServers(self: *Agent) bool {
    if (self.sub or self.compaction_request or self.model_calls_this_turn > 1) return false;
    const text = @import("messages.zig").latestUserText(self.messages.items);
    if (text.len == 0) return false;
    const reg_tools: []const mcp.Tool = if (self.registry) |reg| reg.snapshot().tools else &.{};
    const msg_alloc = self.historyAlloc();
    var loaded: std.ArrayList(u8) = .empty;
    for (reg_tools, 0..) |tool, i| {
        const server = tool.serverName();
        if (!firstOfServer(reg_tools[0..i], server) or !names(text, server)) continue;
        if (gate.serverCost(reg_tools, server) > budget_bytes) continue;
        for (reg_tools) |t| if (std.mem.eql(u8, t.serverName(), server) and gate.blocked(reg_tools, t.qualified_name)) {
            gate.autoLoad(self.arena, reg_tools, t.qualified_name);
            loaded.print(msg_alloc, "{s}{s}", .{ if (loaded.items.len == 0) "" else ", ", t.qualified_name }) catch {};
        };
    }
    const mcp_loaded = loaded.items.len > 0;
    namedNatives(self, msg_alloc, text, &loaded);
    const page = pageTools(self, msg_alloc, text, &loaded);
    if (loaded.items.len == 0) return false;
    note(self, loaded.items, mcp_loaded, page);
    return true;
}

/// Folded natives a message asks for outright. A request to split work across
/// subagents spawns them and waits on what they return, so both load with the
/// request instead of one load call each. A peer wake says "peer_message
/// action=inbox": the turn it starts reads the inbox first, and on Claude
/// Agent a call to the unloaded tool is refused by Claude Code itself
/// ("No such tool available"), which also costs a fresh session (ADR 0311).
const named_natives = [_]struct { words: []const []const u8, tools: []const []const u8 }{
    .{ .words = &.{ "subagent", "subagents", "sub-agent", "sub-agents" }, .tools = &.{ "subagent", "agent_output" } },
    .{ .words = &.{"peer_message"}, .tools = &.{"peer_message"} },
};

fn among(word: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.ascii.eqlIgnoreCase(word, choice)) return true;
    return false;
}

/// Match a direct assignment ("have two readers…"), not arbitrary mentions of
/// a worker pool or of parallel code. This exposes schemas; it never spawns.
fn requestsWorkers(text: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \r\n\t,.;:!?()[]{}\"`");
    var previous: []const u8 = "";
    var seeking = false;
    while (words.next()) |word| {
        if (seeking and among(word, &.{ "reader", "readers", "worker", "workers", "reviewer", "reviewers", "agent", "agents" })) return true;
        if (among(word, &.{ "use", "ask", "launch", "assign", "spawn" }) or (std.ascii.eqlIgnoreCase(word, "have") and (previous.len == 0 or among(previous, &.{ "please", "and", "then" })))) {
            seeking = !among(previous, &.{ "not", "never", "don't", "don’t" });
        } else if (!among(word, &.{ "a", "an", "one", "two", "three", "four", "2", "3", "4", "some", "several", "separate", "independent", "parallel", "background" })) seeking = false;
        previous = word;
    }
    return false;
}

fn namedNatives(root: ?*Agent, arena: std.mem.Allocator, text: []const u8, loaded: *std.ArrayList(u8)) void {
    const fold = @import("native_fold.zig");
    for (named_natives) |entry| {
        const asked = for (entry.words) |w| {
            if (names(text, w)) break true;
        } else false;
        if (!asked and !(std.mem.eql(u8, entry.tools[0], "subagent") and requestsWorkers(text))) continue;
        for (entry.tools) |tool| if (fold.blocked(tool)) {
            _ = loadNative(root, arena, tool, loaded);
        };
    }
}

fn loadNative(root: ?*Agent, arena: std.mem.Allocator, tool: []const u8, loaded: *std.ArrayList(u8)) bool {
    if (root) |agent| {
        if (@import("unharnessed_mode.zig").enabled() or @import("hard_policy_context.zig").checkAgent(agent, arena, "tool.use", tool) != null) return false;
        if ((@import("native_fold_load.zig").canLoadFoldedSpec(arena, tool) catch null) == null) return false;
    }
    @import("native_fold.zig").markLoaded(tool);
    loaded.print(arena, "{s}{s}", .{ if (loaded.items.len == 0) "" else ", ", tool }) catch {};
    return true;
}

/// A page is judged by looking at it, so a request for one brings the renderer
/// and the design skill. --lean drops both from the catalog and the listing, so
/// a one-shot could not reach them: it drove a browser by hand or did not look.
/// Elsewhere they are listed, and load only before the session's first reply:
/// later, a changed catalog would cost the cached prefix.
fn pageTools(self: *Agent, arena: std.mem.Allocator, text: []const u8, loaded: *std.ArrayList(u8)) bool {
    const fold = @import("native_fold.zig");
    const page = @import("worker_web_qa.zig");
    if (!fold.blocked("web_qa") or !page.wantsPage(text, false)) return false;
    if (!@import("no_local_tools.zig").lean and !beforeFirstReply(self.messages.items)) return false;
    if (!loadNative(self, arena, "web_qa", loaded)) return false;
    if (fold.blocked("skill")) _ = loadNative(self, arena, "skill", loaded);
    return true;
}

fn beforeFirstReply(items: []const std.json.Value) bool {
    for (items) |m| {
        if (m != .object) continue;
        const role = m.object.get("role") orelse return false; // a tool or reasoning item: the model has answered
        if (role != .string or std.mem.eql(u8, role.string, "assistant") or std.mem.eql(u8, role.string, "model")) return false;
    }
    return true;
}

/// Tell the model the load already happened. A prompt that says "load its
/// schemas" otherwise still gets a load_tool_schemas call, and with it the
/// round trip the preload exists to save. The note carries what that call's
/// result would have said about result shapes (ADR 0225): without it the
/// model coded against full rows, met slimmed ones, and spent calls finding
/// the real shape.
fn note(self: *Agent, tools: []const u8, mcp_loaded: bool, page: bool) void {
    const msg_alloc = self.historyAlloc();
    const head = std.fmt.allocPrint(msg_alloc, "Already loaded for this turn: {s}. Their schemas are attached and the tools are callable now. A request to load these schemas is already satisfied: do not call load_tool_schemas for them or for their server; call the tools directly.", .{tools}) catch return;
    const shaped = if (mcp_loaded) @import("mcp_shapes.zig").annotate(self.gpa, msg_alloc, self.io, self.agent_cwd, head) catch head else head;
    // A fetch-then-write task is one rlm step: each() makes the calls, write_file
    // saves the binds, and bash() builds the file from them.
    const base = if (mcp_loaded and @import("rlm.zig").available) std.fmt.allocPrint(msg_alloc, "{s}\n{s}", .{ shaped, rlm_hint }) catch shaped else shaped;
    const text = if (page) std.fmt.allocPrint(msg_alloc, "{s}\n{s}", .{ base, @import("worker_web_qa.zig").note }) catch base else base;
    var msg = @import("named_work.zig").userNudge(msg_alloc, self.provider.kind, text) catch return;
    if (msg != .object) return;
    msg.object.put(msg_alloc, @import("session_wake.zig").origin_key, .{ .string = "notification" }) catch return;
    self.messages.append(msg) catch {};
}

const rlm_hint = "To fetch from these tools and write a file from the results, one rlm script can do it in one step: each() makes the calls, write_file saves the binds, and bash() builds the file from the saved results.";

fn firstOfServer(before: []const mcp.Tool, server: []const u8) bool {
    for (before) |t| if (std.mem.eql(u8, t.serverName(), server)) return false;
    return true;
}

/// True when `text` names `server`, one of its `mcp__<server>__<tool>` names,
/// or a compound (`_` / `-`, >= 5 chars) `original_name` belonging to `server`.
pub fn namesServerOrTool(text: []const u8, reg_tools: []const mcp.Tool, server: []const u8) bool {
    if (names(text, server)) return true;
    for (reg_tools) |t| {
        if (!std.mem.eql(u8, t.serverName(), server)) continue;
        if (names(text, t.qualified_name)) return true;
        if (t.original_name.len >= 5 and
            (std.mem.indexOfScalar(u8, t.original_name, '_') != null or std.mem.indexOfScalar(u8, t.original_name, '-') != null) and
            names(text, t.original_name)) return true;
    }
    return false;
}

/// Whether `text` names `server` as a whole word, ignoring case. Words are
/// runs of letters, digits, `-` and `_`, the characters server names use.
pub fn names(text: []const u8, server: []const u8) bool {
    if (server.len == 0) return false;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !wordChar(text[i])) i += 1;
        const start = i;
        while (i < text.len and wordChar(text[i])) i += 1;
        if (i > start and std.ascii.eqlIgnoreCase(text[start..i], server)) return true;
    }
    return false;
}

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

test "asking for subagents loads subagent and agent_output with the request (ADR 0231)" {
    const fold = @import("native_fold.zig");
    fold.clearLoadedSession();
    defer fold.clearLoadedSession();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var loaded: std.ArrayList(u8) = .empty;
    namedNatives(null, arena_state.allocator(), "Fix the parser and run the tests.", &loaded);
    try std.testing.expectEqual(@as(usize, 0), loaded.items.len);
    namedNatives(null, arena_state.allocator(), "Split the 8 issues across two sibling subagents.", &loaded);
    if (fold.enabled) {
        try std.testing.expectEqualStrings("subagent, agent_output", loaded.items);
        try std.testing.expect(fold.isLoaded("subagent") and fold.isLoaded("agent_output"));
    }
}

test "a page request brings web_qa, the skill and the render note, one-shot included (ADR 0422)" {
    const fold = @import("native_fold.zig");
    const nlt = @import("no_local_tools.zig");
    if (!fold.enabled) return error.SkipZigTest;
    const was_lean = nlt.lean;
    defer nlt.lean = was_lean;
    defer fold.clearLoadedSession();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { lean: bool, replied: bool, ask: []const u8, loads: bool };
    for ([_]Case{
        .{ .lean = true, .replied = false, .ask = "Build a landing page in index.html", .loads = true },
        .{ .lean = true, .replied = true, .ask = "Restyle the pricing page", .loads = true },
        .{ .lean = true, .replied = false, .ask = "Fix the parser and add a test", .loads = false },
        .{ .lean = false, .replied = false, .ask = "Build a landing page in index.html", .loads = true },
        .{ .lean = false, .replied = true, .ask = "Restyle the pricing page", .loads = false },
    }) |c| {
        fold.clearLoadedSession();
        nlt.lean = c.lean;
        var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, "codegraff", .openai, "deepseek-flash");
        agent.messages = std.json.Array.init(a);
        if (c.replied) try agent.messages.append(try @import("messages.zig").textMessage(a, "assistant", "Done."));
        try agent.messages.append(try @import("messages.zig").textMessage(a, "user", c.ask));
        const before = agent.messages.items.len;
        try std.testing.expectEqual(c.loads, namedServers(&agent));
        try std.testing.expectEqual(c.loads, fold.isLoaded("web_qa") and fold.isLoaded("skill"));
        try std.testing.expectEqual(before + @intFromBool(c.loads), agent.messages.items.len);
        if (!c.loads) continue;
        const said = try std.json.Stringify.valueAlloc(a, agent.messages.items[before], .{});
        try std.testing.expect(std.mem.indexOf(u8, said, "web_qa, skill") != null);
        try std.testing.expect(std.mem.indexOf(u8, said, "load the `frontend-design` skill before you write markup") != null);
        // Loaded once: the next request neither loads nor repeats the note.
        try std.testing.expect(!namedServers(&agent));
    }
}

test "natural worker assignments reveal delegation without loading it for implementation discussion" {
    try std.testing.expect(requestsWorkers("Please have two readers check the sources in parallel."));
    try std.testing.expect(requestsWorkers("Use independent workers to verify the results."));
    for ([_][]const u8{ "Fix the worker pool.", "We have two workers in the queue.", "Use a thread pool with two workers.", "Do not use two reviewers.", "Don't spawn a worker.", "Read a file yourself." }) |text| try std.testing.expect(!requestsWorkers(text));
}

test "a peer wake loads peer_message with the turn it starts (ADR 0311)" {
    const fold = @import("native_fold.zig");
    fold.clearLoadedSession();
    defer fold.clearLoadedSession();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var loaded: std.ArrayList(u8) = .empty;
    namedNatives(null, arena_state.allocator(), "Message the peer when you are done.", &loaded);
    try std.testing.expectEqual(@as(usize, 0), loaded.items.len);
    namedNatives(null, arena_state.allocator(), "[peer] 1 unread from lead \u{2014} parked; peer_message action=inbox when relevant", &loaded);
    if (fold.enabled) {
        try std.testing.expectEqualStrings("peer_message", loaded.items);
        try std.testing.expect(fold.isLoaded("peer_message"));
    }
}

test "compaction_request mentioning peer_message in persists_note does not preload tools or bust cache_fork" {
    const fold = @import("native_fold.zig");
    fold.clearLoadedSession();
    defer fold.clearLoadedSession();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var msgs = std.json.Array.init(a);
    try msgs.append(try @import("messages.zig").textMessage(a, "user", "Who is live and what they said are pull: peer_message action=list / action=inbox"));
    var agent: Agent = .{
        .gpa = std.testing.allocator,
        .arena = a,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = "codegraff", .kind = .openai, .auth = .bearer, .url = "", .api_key = "k", .model = "kimi-k3.1-pro", .context = 1_048_576 },
        .messages = msgs,
        .sub = false,
        .label = "main",
        .out = null,
        .compaction_request = true,
    };
    try std.testing.expect(!namedServers(&agent));
    try std.testing.expect(!fold.isLoaded("peer_message"));
    try std.testing.expectEqual(@as(usize, 1), agent.messages.items.len);
}

test "a server is named only as a whole word, in any case" {
    try std.testing.expect(names("This workspace has a Linear-shaped MCP server named linear (stdio).", "linear"));
    try std.testing.expect(names("check LINEAR for open bugs", "linear"));
    try std.testing.expect(names("use codedb-pro to search", "codedb-pro"));
    try std.testing.expect(!names("the linearity of the fit", "linear"));
    try std.testing.expect(!names("codedb-pro-extra", "codedb-pro"));
    try std.testing.expect(!names("", "linear"));

    const tools = [_]mcp.Tool{.{
        .server_name = "linear",
        .server_index = 0,
        .original_name = "list_issues",
        .qualified_name = "mcp__linear__list_issues",
        .description = "List issues",
        .input_schema = .null,
    }};
    try std.testing.expect(namesServerOrTool("Call list_issues to fetch the open tickets", &tools, "linear"));
    try std.testing.expect(namesServerOrTool("Run mcp__linear__list_issues now", &tools, "linear"));
    try std.testing.expect(!namesServerOrTool("List the local files", &tools, "linear"));
}
