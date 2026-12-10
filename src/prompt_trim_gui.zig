//! The full GUI verification rules, delivered late (ADR 0403).
//!
//! The trimmed root prompt carries only prompt_trim.gui_stub, which already
//! holds every hard safety rule (desktop preserved, headless/offscreen by
//! default, no focus, activation or global input without explicit opt-in). The
//! full gui_verification.guidance reaches the model once GUI work is in play,
//! as a hot-context update (hot_context.zig, #1333): a keyed notice placed
//! before the pending prompt, so the cached prefix is never rewritten.
//!
//! Triggers (sticky for the process once seen), biased toward firing:
//!  - any human prompt in the history names GUI work (every text block);
//!  - a tool call drives a GUI: a GUI-named tool (computer use, browser,
//!    simulator, screenshot, web QA), or a command or code input that
//!    launches or scripts one (`open`, osascript, simctl, a browser,
//!    pyautogui, a `.app` bundle, …).
//! A tool trigger can only arm after the call that launched the GUI, and a
//! plain binary launch (`./zig-out/bin/demo`, `cargo run`) is not
//! recognisable as GUI; the stub is what covers both.
//! Compaction drops hot-context messages (hot_context.afterCompact), so the
//! next request re-delivers the rules while the trigger holds.

const std = @import("std");
const Value = std.json.Value;
const prompt_trim = @import("prompt_trim.zig");
const hot_context = @import("hot_context.zig");
const messages_mod = @import("messages.zig");

pub const key = "core/gui_verification";
const ci = @import("mcp_schema_gate.zig").containsIgnoreCase;

var g_needed: std.atomic.Value(bool) = .init(false);

pub fn resetForTest() void {
    g_needed.store(false, .release);
}

pub fn needed() bool {
    return g_needed.load(.acquire);
}

const prompt_words = [_][]const u8{
    "gui",      "guis",      "ui",         "uis",        "ux",         "frontend",   "screenshot", "screenshots",
    "screen",   "screens",   "screencast", "desktop",    "window",     "windows",    "windowed",   "app",
    "apps",     "launch",    "launches",   "launching",  "simulator",  "simulators", "emulator",   "emulators",
    "click",    "clicks",    "clicking",   "browser",    "browsers",   "chrome",     "chromium",   "firefox",
    "safari",   "webkit",    "webview",    "foreground", "mouse",      "computer",   "swiftui",    "appkit",
    "uikit",    "gpui",      "tauri",      "electron",   "javafx",     "flutter",    "qt",         "gtk",
    "wpf",      "winui",     "winforms",   "xcode",      "playwright", "puppeteer",  "selenium",   "visual",
    "visually", "render",    "renders",    "rendering",  "rendered",   "preview",    "previews",   "button",
    "buttons",  "dialog",    "modal",      "popup",      "menu",       "tray",       "ios",        "ipados",
    "macos",    "iphone",    "ipad",       "android",    "html",       "css",        "webpage",    "website",
    "headless", "offscreen", "pixel",      "pixels",
};

/// Whether a human prompt names GUI work (whole words, case-insensitive).
pub fn promptWantsGui(prompt: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, prompt, " \t\r\n,.;:!?()[]{}\"'`/-_*<>=+|&@#");
    while (words.next()) |w| {
        for (prompt_words) |p| if (std.ascii.eqlIgnoreCase(w, p)) return true;
    }
    return false;
}

/// Whether any human prompt in `items` names GUI work. Every text block
/// counts (an ACP prompt may put attached context first), and so does an
/// earlier prompt: a steer or follow-up may have landed after it, and a
/// resumed session starts with a fresh trigger.
pub fn historyWantsGui(items: []const Value) bool {
    for (items) |m| {
        if (messages_mod.userPromptText(m) == null) continue;
        const content = m.object.get("content") orelse continue;
        if (content == .string) {
            if (promptWantsGui(content.string)) return true;
            continue;
        }
        if (content != .array) continue;
        for (content.array.items) |block| {
            if (block != .object) continue;
            const tx = block.object.get("text") orelse continue;
            if (tx == .string and promptWantsGui(tx.string)) return true;
        }
    }
    return false;
}

const command_markers = [_][]const u8{
    "osascript",     "screencapture", "simctl",              "devicectl",       "xdotool",            "ydotool",       "cliclick",
    "wmctrl",        "wtype",         "xvfb",                "playwright",      "puppeteer",          "selenium",      "appium",
    "xcodebuild",    "tauri",         "electron",            "gpui",            "javafx",             "qmlscene",      "wails dev",
    "flutter run",   "swift run",     "cargo run --example", "adb shell input", "adb shell am start", "emulator -avd", "chrome",
    "chromium",      "firefox",       "msedge",              "safari",          "webbrowser",         "pyautogui",     "pynput",
    "cgevent",       "nsworkspace",   "screenshot",          "import -window",  "scrot",              "gtk-launch",    "kstart",
    "start-process", "invoke-item",   "explorer.exe",        "/c start",        "/applications/",     ".app/",         ".app'",
    ".app\"",
};

/// Launcher commands, matched as whole tokens anywhere in a command.
const launch_tokens = [_][]const u8{ "open", "/usr/bin/open", "xdg-open", "gio", "gnome-open", "kde-open", "kde-open5", "grim", "explorer" };

/// Whether a shell command launches or scripts a GUI.
pub fn commandDrivesGui(command: []const u8) bool {
    for (command_markers) |m| if (ci(command, m)) return true;
    var words = std.mem.tokenizeAny(u8, command, " \t\r\n;&|()");
    while (words.next()) |w| {
        for (launch_tokens) |t| if (std.mem.eql(u8, w, t)) return true;
        if (w.len > 4 and std.ascii.endsWithIgnoreCase(w, ".app")) return true;
    }
    // Windows `start` launches whatever it is given; only as a command head,
    // so `npm start` stays a script run.
    var segments = std.mem.tokenizeAny(u8, command, ";&|\r\n");
    while (segments.next()) |seg| {
        var head = std.mem.tokenizeAny(u8, seg, " \t(");
        if (head.next()) |w| if (std.ascii.eqlIgnoreCase(w, "start")) return true;
    }
    return false;
}

/// Whether script code (python_repl, rlm, eval) launches or scripts a GUI:
/// the command markers, or a string literal that reads as such a command
/// (`subprocess.run(["open", ...])`, `os.system("open -a X")`). A bare
/// `open(path)` call is file I/O and does not count.
pub fn codeDrivesGui(code: []const u8) bool {
    for (command_markers) |m| if (ci(code, m)) return true;
    var i: usize = 0;
    while (i < code.len) : (i += 1) {
        const q = code[i];
        if (q != '"' and q != '\'') continue;
        const end = std.mem.indexOfScalarPos(u8, code, i + 1, q) orelse break;
        if (commandDrivesGui(code[i + 1 .. end])) return true;
        i = end;
    }
    return false;
}

const tool_markers = [_][]const u8{ "computer", "nanocua", "screenshot", "browser", "playwright", "puppeteer", "selenium", "simulator", "emulator", "chrome", "web_qa" };

fn strField(input: Value, name: []const u8) ?[]const u8 {
    const v = input.object.get(name) orelse return null;
    return if (v == .string) v.string else null;
}

/// Whether a tool call drives a GUI: a GUI-named tool, or any tool whose
/// command or code input launches or scripts one.
pub fn callDrivesGui(name: []const u8, input: Value) bool {
    for (tool_markers) |m| if (ci(name, m)) return true;
    if (input != .object) return false;
    for ([_][]const u8{ "command", "cmd" }) |f| if (strField(input, f)) |c| if (commandDrivesGui(c)) return true;
    for ([_][]const u8{ "code", "script" }) |f| if (strField(input, f)) |c| if (codeDrivesGui(c)) return true;
    return false;
}

/// exec.execReservedTool: every dispatched call, root or worker, including
/// the host calls an rlm script makes.
pub fn noteToolCall(name: []const u8, input: Value) void {
    if (!prompt_trim.enabled or needed()) return;
    if (callDrivesGui(name, input)) g_needed.store(true, .release);
}

/// The hot-context text carrying the full rules.
pub fn updateText(a: std.mem.Allocator) ![]const u8 {
    const full = std.mem.trimStart(u8, @import("gui_verification.zig").guidance, "\n");
    return std.fmt.allocPrint(a, "<context key=\"" ++ key ++ "\">\nGUI work is in play. These GUI verification rules extend the short rule in the system prompt.\n{s}\n</context>", .{full});
}

fn carriesUpdate(a: std.mem.Allocator, m: Value) bool {
    if (!hot_context.isHotContext(m)) return false;
    const bytes = std.json.Stringify.valueAlloc(a, m, .{}) catch return false;
    return std.mem.indexOf(u8, bytes, "key=\\\"" ++ key ++ "\\\"") != null;
}

fn delivered(a: std.mem.Allocator, items: []const Value) bool {
    for (items) |m| if (carriesUpdate(a, m)) return true;
    return false;
}

fn isHumanPrompt(m: Value) bool {
    return messages_mod.userPromptText(m) != null;
}

/// turn_inbox.deliver, right after hot_context.deliver, before every model
/// request (so a tool trigger lands on the next request of the same turn).
/// Root only: subagents carry the full rules in their own prompt.
pub fn deliver(self: anytype) void {
    if (!prompt_trim.enabled or self.sub) return;
    if (!needed() and historyWantsGui(self.messages.items))
        g_needed.store(true, .release);
    if (!needed() or delivered(self.arena, self.messages.items)) return;
    const body = updateText(self.arena) catch return;
    const msg = hot_context.retyped(self.arena, self.provider.kind, body) catch return;
    const items = self.messages.items;
    if (items.len > 0 and isHumanPrompt(items[items.len - 1]))
        self.messages.insert(items.len - 1, msg) catch return
    else
        self.messages.append(msg) catch return;
    @import("prompt_cache_hud.zig").noteHot(key);
}

test {
    _ = @import("prompt_trim_gui_tests.zig");
}
