//! ADR 0422: a child given web page work can render what it makes. A worker's
//! catalog is the compile-time base set, so `web_qa` was root-only, and only
//! the root prompt lists the bundled skills. A worker asked to build a page
//! had no renderer and no way to know the design skill exists: it finished
//! without looking, or it wrote its own screenshot script.
//!
//! The grant follows the brief, so a worker on any other task pays nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Agent = @import("agent.zig").Agent;
const Provider = @import("provider.zig").Provider;
const schema = @import("schema.zig");
const web_qa = @import("web_qa.zig");
const messages_mod = @import("messages.zig");

/// Also the mark a resumed worker's history is recognized by.
const note_head = "[web page work]";
pub const note = note_head ++ " If this task changes how a page looks: load the `frontend-design` skill before you write markup. Before you finish, render the page with `web_qa` at 1440x900 and 390x844 with full_page, read its audit, look at the screenshots, and fix what is wrong. Say in your report what you rendered and what you fixed.";
const read_only_note = note_head ++ " You can render the page with `web_qa` (1440x900 and 390x844, full_page) and judge the screenshots and its audit, not only the source. The `frontend-design` skill has the checklist.";

/// One of these words is enough on its own.
const page_words = [_][]const u8{
    "html",      "htm",      "css",     "scss",     "tailwind", "jsx",    "tsx",      "svelte",    "astro",
    "website",   "websites", "webpage", "webpages", "homepage", "web_qa", "frontend", "front-end", "microsite",
    "storybook",
};
/// Two words in a row, for terms whose parts are common on their own.
const page_pairs = [_][2][]const u8{
    .{ "landing", "page" },   .{ "home", "page" },    .{ "web", "page" },        .{ "web", "pages" },     .{ "web", "app" },
    .{ "web", "ui" },         .{ "web", "design" },   .{ "web", "site" },        .{ "front", "end" },     .{ "marketing", "site" },
    .{ "marketing", "page" }, .{ "pricing", "page" }, .{ "react", "component" }, .{ "vue", "component" },
};
/// A read-only child is offered the tool only when the brief is about looks:
/// "explain how the HTML parser works" has nothing to render.
const look_words = [_][]const u8{
    "design", "layout", "visual", "visually", "render",  "rendered",   "renders", "responsive",    "contrast", "screenshot", "screenshots",
    "looks",  "ui",     "ux",     "style",    "styling", "typography", "mobile",  "accessibility",
};

fn anyOf(word: []const u8, list: []const []const u8) bool {
    for (list) |w| if (std.ascii.eqlIgnoreCase(word, w)) return true;
    return false;
}

/// Whether `prompt` is about a web page someone will look at.
pub fn wantsPage(prompt: []const u8, read_only: bool) bool {
    var page = false;
    var look = !read_only;
    var prev: []const u8 = "";
    var words = std.mem.tokenizeAny(u8, prompt, " \t\r\n,.;:!?()[]{}\"'`/*<>=+|&@#");
    while (words.next()) |word| {
        if (anyOf(word, &page_words)) page = true;
        for (page_pairs) |pair| {
            if (std.ascii.eqlIgnoreCase(prev, pair[0]) and std.ascii.eqlIgnoreCase(word, pair[1])) page = true;
        }
        if (anyOf(word, &look_words)) look = true;
        if (page and look) return true;
        prev = word;
    }
    return false;
}

fn alreadyBriefed(items: []const Value) bool {
    for (items) |m| {
        const text = messages_mod.userPromptText(m) orelse continue;
        if (std.mem.indexOf(u8, text, note_head) != null) return true;
    }
    return false;
}

/// Decide the grant once per run and return the task with the note, if one is
/// due. A resumed worker that was briefed keeps the tool (dropping it would
/// also change its cached catalog) and is not told again.
pub fn brief(agent: *Agent, kind: []const u8, prompt: []const u8, task: []const u8) ![]const u8 {
    agent.worker_web_qa = false;
    if (!agent.sub or agent.text_only or agent.synthesis.enabled or std.mem.eql(u8, kind, "judge_task")) return task;
    if (!web_qa.available()) return task; // not the root catalog: --lean leaves the tool out of that until a page is asked for
    if (@import("hard_policy_context.zig").checkAgent(agent, agent.arena, "tool.use", web_qa.tool_name) != null) return task;
    if (alreadyBriefed(agent.messages.items)) {
        agent.worker_web_qa = true;
        return task;
    }
    if (!wantsPage(prompt, agent.read_only)) return task;
    agent.worker_web_qa = true;
    return std.fmt.allocPrint(agent.arena, "{s}\n\n{s}", .{ task, if (agent.read_only) read_only_note else note });
}

/// agent_catalog.rebuildWorkerTools calls this after the inherited tools.
pub fn offer(agent: *Agent) void {
    if (!agent.worker_web_qa) return;
    if (withWebQa(agent.arena, agent.provider.kind, agent.toolsJson())) |built| agent.worker_tools = built;
}

fn entryName(entry: Value) []const u8 {
    if (entry != .object) return "";
    const f = entry.object.get("function") orelse entry;
    if (f != .object) return "";
    const n = f.object.get("name") orelse return "";
    return if (n == .string) n.string else "";
}

/// `base` plus the tool, or null when it is there already or `base` is not an
/// array. Eager on Responses, so hosted tool search leaves it callable.
fn withWebQa(arena: Allocator, kind: Provider.Kind, base: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, base, .{}) catch return null;
    if (parsed != .array) return null;
    for (parsed.array.items) |entry| if (std.mem.eql(u8, entryName(entry), web_qa.tool_name)) return null;
    const head = std.mem.trimEnd(u8, base, " \t\r\n");
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    const written = if (kind == .responses)
        schema.writeEagerResponsesEntry(&s, web_qa.tool_name, web_qa.desc, .{ .raw = web_qa.input_schema })
    else
        schema.writeToolEntry(&s, kind, web_qa.tool_name, web_qa.desc, .{ .raw = web_qa.input_schema });
    written catch return null;
    return std.fmt.allocPrint(arena, "{s}{s}{s}]", .{
        head[0 .. head.len - 1],
        if (parsed.array.items.len == 0) "" else ",",
        aw.writer.buffered(),
    }) catch null;
}

const testing = std.testing;

test "web_qa brief: page work is recognized, other work is not (ADR 0422)" {
    for ([_][]const u8{
        "Build a landing page for a pottery studio in site/index.html",
        "Restyle the pricing page",
        "Fix the header in src/App.tsx",
        "Make the marketing site feel less generic",
    }) |p| try testing.expect(wantsPage(p, false));
    for ([_][]const u8{
        "Fix the parser and add a test",
        "Design the retry policy for the scheduler",
        "Fix the terminal UI wake bug in src/tui.zig",
        "Summarize the page table code",
    }) |p| try testing.expect(!wantsPage(p, false));
    // A read-only child must be judging how something looks.
    try testing.expect(wantsPage("Review the layout of site/index.html", true));
    try testing.expect(!wantsPage("Explain how the HTML parser works", true));
}

fn testWorker(a: Allocator, kind: Provider.Kind) !Agent {
    var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, "anthropic", kind, "claude-opus-5-6");
    agent.sub = true;
    agent.messages = std.json.Array.init(a);
    return agent;
}

test "web_qa brief: a page worker gets the tool on every wire and the note once (ADR 0422)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]Provider.Kind{ .anthropic, .openai, .responses, .interactions }) |kind| {
        var agent = try testWorker(a, kind);
        const before = agent.toolsJson();
        try testing.expect(std.mem.indexOf(u8, before, "\"web_qa\"") == null);
        const task = try brief(&agent, "subagent", "Build index.html", "Build index.html");
        try testing.expect(std.mem.endsWith(u8, task, note));
        offer(&agent);
        const built = try std.json.parseFromSliceLeaky(Value, a, agent.toolsJson(), .{});
        const base = try std.json.parseFromSliceLeaky(Value, a, before, .{});
        try testing.expectEqual(base.array.items.len + 1, built.array.items.len);
        try testing.expectEqualStrings("web_qa", entryName(built.array.items[built.array.items.len - 1]));
        offer(&agent); // a catalog refresh must not add a second one
        const again = try std.json.parseFromSliceLeaky(Value, a, agent.toolsJson(), .{});
        try testing.expectEqual(built.array.items.len, again.array.items.len);

        // Resumed: the follow-up names no page, the tool stays, the note is not repeated.
        try agent.messages.append(try messages_mod.textMessage(a, "user", task));
        try testing.expectEqualStrings("Tighten the header", try brief(&agent, "subagent", "Tighten the header", "Tighten the header"));
        try testing.expect(agent.worker_web_qa);
    }
}

test "web_qa brief: a one-shot's page worker gets the tool its trimmed root catalog leaves out (ADR 0422)" {
    const nlt = @import("no_local_tools.zig");
    const fold = @import("native_fold.zig");
    const was_lean = nlt.lean;
    defer nlt.lean = was_lean;
    fold.clearLoadedSession();
    nlt.lean = true;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var agent = try testWorker(arena_state.allocator(), .openai);
    _ = try brief(&agent, "subagent", "Build index.html", "Build index.html");
    offer(&agent);
    try testing.expectEqual(@as(usize, 0), web_qa.catalogExtras().len);
    try testing.expect(std.mem.indexOf(u8, agent.toolsJson(), "\"web_qa\"") != null);
}

test "web_qa brief: other workers, judges and synthesis keep their catalog (ADR 0422)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var agent = try testWorker(a, .anthropic);
    const before = agent.toolsJson();
    try testing.expectEqualStrings("Fix the parser", try brief(&agent, "subagent", "Fix the parser", "Fix the parser"));
    offer(&agent);
    try testing.expectEqualStrings(before, agent.toolsJson());
    _ = try brief(&agent, "judge_task", "Judge index.html", "Judge index.html");
    try testing.expect(!agent.worker_web_qa);
    agent.synthesis.enabled = true;
    _ = try brief(&agent, "subagent", "Build index.html", "Build index.html");
    try testing.expect(!agent.worker_web_qa);
    agent.synthesis.enabled = false;
    agent.read_only = true;
    const reviewed = try brief(&agent, "subagent", "Review the design of index.html", "Review the design of index.html");
    try testing.expect(std.mem.endsWith(u8, reviewed, read_only_note));
}
