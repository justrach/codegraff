//! ADR 0403 late GUI rules: triggers, the hot-context update, no duplicates,
//! re-delivery after compaction drops it, and a no-op under GRAFF_PROMPT_TRIM=0.

const std = @import("std");
const testing = std.testing;
const Value = std.json.Value;
const trim = @import("prompt_trim.zig");
const gui = @import("prompt_trim_gui.zig");
const hot_context = @import("hot_context.zig");
const messages = @import("messages.zig");
const Kind = @import("provider.zig").Provider.Kind;

const FakeAgent = struct {
    sub: bool = false,
    arena: std.mem.Allocator,
    messages: std.json.Array,
    provider: struct { kind: Kind } = .{ .kind = .responses },
};

fn updates(a: std.mem.Allocator, items: []const Value) !usize {
    var n: usize = 0;
    for (items) |m| if (hot_context.isHotContext(m)) {
        const bytes = try std.json.Stringify.valueAlloc(a, m, .{});
        if (std.mem.indexOf(u8, bytes, gui.key) != null) n += 1;
    };
    return n;
}

fn json(a: std.mem.Allocator, s: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, s, .{});
}

test "GUI triggers: prompts naming GUI work, GUI launches and computer-use calls" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "take a screenshot of the settings page", "check the UI renders", "run it in the iOS Simulator", "click the Save button" }) |p|
        try testing.expect(gui.promptWantsGui(p));
    for ([_][]const u8{ "fix the parser and run the tests", "build the guide", "refactor build.zig" }) |p|
        try testing.expect(!gui.promptWantsGui(p));
    for ([_][]const u8{ "open -a Simulator", "cd x && open http://localhost:3000", "xcrun simctl boot X", "osascript -e 'tell app'", "zig build run && ./zig-out/Foo.app/Contents/MacOS/Foo", "cargo run --example window" }) |c|
        try testing.expect(gui.commandDrivesGui(c));
    for ([_][]const u8{ "zig build test", "git log --oneline", "grep -rn opener src" }) |c|
        try testing.expect(!gui.commandDrivesGui(c));
    try testing.expect(gui.callDrivesGui("shell", try json(a, "{\"command\":\"open -g build/App.app\"}")));
    try testing.expect(!gui.callDrivesGui("shell", try json(a, "{\"command\":\"ls\"}")));
    try testing.expect(gui.callDrivesGui("mcp__nanocua__app_click", try json(a, "{}")));
    try testing.expect(!gui.callDrivesGui("read_file", try json(a, "{\"path\":\"open\"}")));
}

test "GUI triggers: app launches, browsers, input/capture tools and launchers the first trigger set missed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "launch the app and check it", "does the dialog render on the iPhone", "open it in Chrome", "check the macOS menu bar item", "verify the HTML page" }) |p|
        try testing.expect(gui.promptWantsGui(p));
    for ([_][]const u8{
        "google-chrome --new-window http://localhost:3000", "firefox index.html",                    "chromium --app=http://127.0.0.1:8080",
        "start \"\" build\\demo.exe",                       "cmd /c start demo.exe",                 "Start-Process notepad",
        "ls && ./build/Demo.app",                           "xcrun devicectl device process launch", "python3 -c 'import pyautogui; pyautogui.click(1, 1)'",
        "gio open out.png",                                 "adb shell am start -n com.x/.Main",     "wmctrl -a Demo",
        "grim shot.png",                                    "npx wails dev",
    }) |c| if (!gui.commandDrivesGui(c)) {
        std.debug.print("missed GUI command: {s}\n", .{c});
        return error.TestExpectedEqual;
    };
    for ([_][]const u8{ "npm start", "cargo test", "zig build unit", "git status" }) |c|
        try testing.expect(!gui.commandDrivesGui(c));
    // GUI-named tools beyond computer use: browser, simulator and web QA tools.
    for ([_][]const u8{ "mcp__playwright__browser_click", "mcp__ios__simulator_tap", "web_qa" }) |n|
        try testing.expect(gui.callDrivesGui(n, try json(a, "{}")));
    // Command and code inputs of any tool, not only shell: python_repl, rlm, MCP runners.
    try testing.expect(gui.callDrivesGui("python_repl", try json(a, "{\"code\":\"import subprocess\\nsubprocess.run([\\\"open\\\", \\\"-a\\\", \\\"Notes\\\"])\"}")));
    try testing.expect(gui.callDrivesGui("python_repl", try json(a, "{\"code\":\"import os; os.system('open -a Demo')\"}")));
    try testing.expect(gui.callDrivesGui("rlm", try json(a, "{\"code\":\"x = bash(\\\"open -g build/App.app\\\")\"}")));
    try testing.expect(gui.callDrivesGui("mcp__box__run", try json(a, "{\"command\":\"xdg-open out.html\"}")));
    try testing.expect(!gui.callDrivesGui("python_repl", try json(a, "{\"code\":\"with open('data.txt') as f:\\n    print(f.read())\"}")));
    try testing.expect(!gui.callDrivesGui("rlm", try json(a, "{\"code\":\"x = bash(\\\"zig build test\\\")\"}")));
}

test "GUI triggers: every human prompt and text block counts, not only the latest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var items: std.json.Array = .init(a);
    // A GUI request followed by a plain steer before the next request.
    try items.append(try messages.textMessage(a, "user", "take a screenshot of the settings window"));
    try items.append(try messages.textMessage(a, "user", "and keep it short"));
    try testing.expect(!gui.promptWantsGui(messages.latestUserText(items.items)));
    try testing.expect(gui.historyWantsGui(items.items));
    // An ACP-style prompt whose first block is attached context.
    const blocks = try json(a, "{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"notes.md: parser todo\"},{\"type\":\"input_text\",\"text\":\"now check it in the simulator\"}]}");
    try testing.expect(!gui.promptWantsGui(messages.userPromptText(blocks).?));
    try testing.expect(gui.historyWantsGui(&.{blocks}));
    try testing.expect(!gui.historyWantsGui(&.{try messages.textMessage(a, "user", "fix the parser")}));
}

test "prompt trim (default): the full GUI rules arrive once as hot context when the trigger fires" {
    const saved = trim.enabled;
    defer {
        trim.enabled = saved;
        gui.resetForTest();
    }
    trim.enabled = true;
    gui.resetForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var agent: FakeAgent = .{ .arena = a, .messages = .init(a) };

    try agent.messages.append(try messages.textMessage(a, "user", "fix the parser"));
    gui.deliver(&agent);
    try testing.expectEqual(@as(usize, 1), agent.messages.items.len);

    // A GUI prompt: the update lands just before it, developer-role on Responses.
    try agent.messages.append(try messages.textMessage(a, "user", "now take a screenshot of the window"));
    gui.deliver(&agent);
    try testing.expectEqual(@as(usize, 3), agent.messages.items.len);
    const update = agent.messages.items[1];
    try testing.expect(hot_context.isHotContext(update));
    try testing.expectEqualStrings("developer", update.object.get("role").?.string);
    const body = try std.json.Stringify.valueAlloc(a, update, .{});
    try testing.expect(std.mem.indexOf(u8, body, "standalone JavaFX process absent from the app inventory") != null);
    try testing.expect(std.mem.indexOf(u8, body, "GRAFF_GUI_FOREGROUND=1 expresses an authorized launch") != null);
    try testing.expectEqualStrings("now take a screenshot of the window", messages.latestUserText(agent.messages.items));

    // Delivered once; a later plain prompt does not repeat it.
    try agent.messages.append(try messages.textMessage(a, "user", "and fix the parser"));
    gui.deliver(&agent);
    try testing.expectEqual(@as(usize, 1), try updates(a, agent.messages.items));

    // Compaction drops hot-context messages; the sticky trigger re-delivers.
    var i: usize = 0;
    while (i < agent.messages.items.len) {
        if (hot_context.isHotContext(agent.messages.items[i])) _ = agent.messages.orderedRemove(i) else i += 1;
    }
    gui.deliver(&agent);
    try testing.expectEqual(@as(usize, 1), try updates(a, agent.messages.items));

    // Subagents carry the full rules in their own prompt: never delivered there.
    var child: FakeAgent = .{ .sub = true, .arena = a, .messages = .init(a) };
    try child.messages.append(try messages.textMessage(a, "user", "take a screenshot"));
    gui.deliver(&child);
    try testing.expectEqual(@as(usize, 1), child.messages.items.len);
}

test "prompt trim (default): a GUI tool call arms delivery for the next request" {
    const saved = trim.enabled;
    defer {
        trim.enabled = saved;
        gui.resetForTest();
    }
    trim.enabled = true;
    gui.resetForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var agent: FakeAgent = .{ .arena = a, .messages = .init(a), .provider = .{ .kind = .anthropic } };
    try agent.messages.append(try messages.textMessage(a, "user", "verify the build works"));
    gui.noteToolCall("shell", try json(a, "{\"command\":\"zig build test\"}"));
    gui.deliver(&agent);
    try testing.expectEqual(@as(usize, 0), try updates(a, agent.messages.items));
    gui.noteToolCall("shell", try json(a, "{\"command\":\"open -a Simulator\"}"));
    gui.deliver(&agent);
    try testing.expectEqual(@as(usize, 1), try updates(a, agent.messages.items));
}

test "GRAFF_PROMPT_TRIM=0: GUI delivery and the tool trigger are no-ops" {
    const saved = trim.enabled;
    defer {
        trim.enabled = saved;
        gui.resetForTest();
    }
    trim.enabled = false;
    gui.resetForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var agent: FakeAgent = .{ .arena = a, .messages = .init(a) };
    try agent.messages.append(try messages.textMessage(a, "user", "take a screenshot of the window"));
    gui.noteToolCall("shell", try json(a, "{\"command\":\"open -a Simulator\"}"));
    try testing.expect(!gui.needed());
    gui.deliver(&agent);
    try testing.expectEqual(@as(usize, 1), agent.messages.items.len);
}
