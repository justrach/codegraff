//! Request-scoped working guidance for Nib prose-tuned models (ADR 0172,
//! ADR 0433). Composed at request time so model switches never leave prose
//! instructions on another model's prompt. Tool calls and wire behavior stay
//! unchanged.

const std = @import("std");
const Agent = @import("agent.zig").Agent;

/// Bare or vendor-prefixed `nib` / `nib-*` model alias.
pub fn family(model: []const u8) bool {
    const bare = model[if (std.mem.lastIndexOfScalar(u8, model, '/')) |i| i + 1 else 0..];
    return std.ascii.eqlIgnoreCase(bare, "nib") or std.ascii.startsWithIgnoreCase(bare, "nib-");
}

/// Appended to the system prompt by prompt_guidance.append.
pub const note =
    \\
    \\# Nib working guidance
    \\- Output finished prose directly: when asked to draft, rewrite, tighten, or reply to prose, posts, threads, emails, memos, or essays and no workspace tool call is needed, return only the finished text itself. Skip opening acknowledgments ("Sure", "Fair", "Here is"), closing commentary explaining your edits, and trailing offers to tweak unless the user explicitly asks for options or rationale.
    \\- Normalize rough lowercase input to standard English capitalization: even when the user's draft or notes are all-lowercase, start every sentence with a capital letter and capitalize proper nouns, company names, product names, and model names properly unless the user explicitly asks for lowercase or asks to continue a verbatim prefix.
    \\- Keep plainspoken conviction: replace ad-copy taglines and staccato slogan fragments with complete, concrete sentences and direct verbs, without flattening announcements into hedged, sheepish, or apologetic phrasing.
    \\- Zero AI tells outside verbatim quotes and code: never use em-dashes, en-dashes, negative-positive antithesis ("not X, it's Y", "that's not X, that's Y", "X, not Y"), "no X, no Y" pairs or triplets, "that's it" or "that's the whole setup" closers, meta-honesty fillers ("one honest note", "worth noting", "to be honest"), colon-label crutches ("Result:", "Takeaway:"), hashtags, or stock transitions. Preserve every concrete number, name, date, and constraint.
;

pub fn append(self: *Agent, base: []const u8) ![]const u8 {
    if (!family(self.provider.model)) return base;
    return std.mem.concat(self.scratchAlloc(), u8, &.{ base, "\n", note });
}

test "nib family matches bare and vendor-prefixed nib aliases only" {
    for ([_][]const u8{
        "nib",
        "nib-0.1",
        "nib-small-0.1",
        "codegraff/nib-0.1",
        "codegraff/nib-small-0.1",
        "NIB-0.2",
    }) |m| {
        try std.testing.expect(family(m));
    }
    for ([_][]const u8{
        "nibble",
        "hex-nibble",
        "omnib-0.1",
        "gpt-6.3-astra",
        "gemini-3.8-flash",
        "mimo-v2.6-pro",
        "",
    }) |m| {
        try std.testing.expect(!family(m));
    }
}

test "Nib working guidance is request-scoped on OpenAI chat requests, keeps cache prefix stable, and clears on model switches" {
    const testing = std.testing;
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    for ([_][]const u8{ "nib-0.1", "nib-small-0.1" }) |model| {
        var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, "codegraff", .openai, model);
        agent.reasoning = .medium;

        const first_body = try agent.buildBody("[]", false, true, true);
        defer testing.allocator.free(first_body);
        const first = try std.json.parseFromSlice(std.json.Value, a, first_body, .{});
        const first_msgs = first.value.object.get("messages").?.array.items;
        try testing.expectEqualStrings("system", first_msgs[0].object.get("role").?.string);
        const sys = first_msgs[0].object.get("content").?.string;
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, sys, "# Nib working guidance"));
        try testing.expect(std.mem.indexOf(u8, sys, "# Astra working guidance") == null);
        try testing.expect(std.mem.indexOf(u8, sys, "# GPT-5.6 working guidance") == null);
        try testing.expectEqualStrings("low", first.value.object.get("reasoning_effort").?.string);

        const cases = [_]struct { effort: @import("main.zig").ReasoningEffort, want: []const u8 }{
            .{ .effort = .high, .want = "high" },
            .{ .effort = .xhigh, .want = "xhigh" },
            .{ .effort = .max, .want = "xhigh" },
            .{ .effort = .ultra, .want = "xhigh" },
        };
        for (cases) |c| {
            agent.reasoning = c.effort;
            const body = try agent.buildBody("[]", false, true, true);
            defer testing.allocator.free(body);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
            try testing.expectEqualStrings(c.want, parsed.value.object.get("reasoning_effort").?.string);
        }

        agent.reasoning = .medium;
        var followup: std.json.ObjectMap = .empty;
        try followup.put(a, "role", .{ .string = "user" });
        try followup.put(a, "content", .{ .string = "tighten the second paragraph" });
        try agent.messages.append(.{ .object = followup });
        const second_body = try agent.buildBody("[]", false, true, true);
        defer testing.allocator.free(second_body);
        const second = try std.json.parseFromSlice(std.json.Value, a, second_body, .{});
        const second_msgs = second.value.object.get("messages").?.array.items;
        try testing.expectEqualStrings(sys, second_msgs[0].object.get("content").?.string);
        try testing.expectEqualStrings(
            first.value.object.get("prompt_cache_key").?.string,
            second.value.object.get("prompt_cache_key").?.string,
        );

        for ([_][]const u8{ "grok-4.7", "gpt-6.3-astra", "mimo-v2.6-pro" }) |other| {
            agent.provider.model = other;
            const other_body = try agent.buildBody("[]", false, true, true);
            defer testing.allocator.free(other_body);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, other_body, .{});
            const other_sys = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.string;
            try testing.expect(std.mem.indexOf(u8, other_sys, "# Nib working guidance") == null);
        }
    }

    var child = try @import("agent_request_body_responses.zig").testAgentFor(a, "codegraff", .openai, "nib-small-0.1");
    child.sub = true;
    child.reasoning = .medium;
    const child_body = try child.buildBody("[]", false, true, true);
    defer testing.allocator.free(child_body);
    const child_parsed = try std.json.parseFromSlice(std.json.Value, a, child_body, .{});
    const child_sys = child_parsed.value.object.get("messages").?.array.items[0].object.get("content").?.string;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, child_sys, "# Nib working guidance"));
    try testing.expectEqualStrings("low", child_parsed.value.object.get("reasoning_effort").?.string);
}

test "Nib models skip lean -p fake-done bounce on inline prose rewrites while still retrying empty completions" {
    const testing = std.testing;
    const main_mod = @import("main.zig");
    const no_local_tools = @import("no_local_tools.zig");
    const empty_completion = @import("agent_empty_completion.zig");

    const saved_unattended = main_mod.unattended;
    const saved_lean = no_local_tools.lean;
    const saved_no_local = no_local_tools.enabled;
    main_mod.unattended = true;
    no_local_tools.lean = true;
    no_local_tools.enabled = false;
    defer {
        main_mod.unattended = saved_unattended;
        no_local_tools.lean = saved_lean;
        no_local_tools.enabled = saved_no_local;
    }

    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    var agent = try @import("agent_request_body_responses.zig").testAgentFor(a, "codegraff", .openai, "nib-0.1");
    agent.messages.clearRetainingCapacity();
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "Rewrite this 5-tweet launch thread" });
    try agent.messages.append(.{ .object = user });
    agent.tool_calls_this_turn = 0;
    agent.model_calls_this_turn = 1;

    for ([_][]const u8{ "nib-0.1", "nib-small-0.1" }) |model| {
        agent.provider.model = model;
        try testing.expect(!(try empty_completion.handle(&agent, "1/ We're launching today.", agent.messages.items.len)));
    }

    agent.provider.model = "deepseek-v4-flash";
    try testing.expect(try empty_completion.handle(&agent, "1/ We're launching today.", agent.messages.items.len));
}
