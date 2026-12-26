//! Lightweight headless-Chromium DOM, CSS, console, and screenshot QA tool (`web_qa`).
//!
//! Inspects loopback dev servers (`localhost`, `127.0.0.1`, `[::1]`, `*.localhost`)
//! or workspace-confined `.html`/`.htm` files across one or more viewports using
//! a zero-dependency Python stdlib CDP driver (`web_qa_driver.py`) that runs the
//! page audit (`web_qa_audit.js`); `web_qa_report.zig` words the result. Captured
//! screenshots are staged through `read_image.stage` so both the vision model
//! and ACP clients receive rendered pixels automatically.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const tools = @import("tools.zig");
const ToolCtx = tools.ToolCtx;
const ToolOutput = tools.ToolOutput;
const schema = @import("schema.zig");
const no_local_tools = @import("no_local_tools.zig");
const native_fold = @import("native_fold.zig");
const harness_policy = @import("harness_policy.zig");
const codedbpro_paths = @import("codedbpro_paths.zig");
const python_repl = @import("python_repl.zig");
const read_image = @import("read_image.zig");
const mcp_stdio = @import("mcp_stdio.zig");
const http = @import("http.zig");

pub const tool_name = "web_qa";

pub const default_timeout_ms: u64 = 20_000;
pub const min_timeout_ms: u64 = 3_000;
pub const max_timeout_ms: u64 = 60_000;
const max_viewports: usize = 4;
const max_selectors: usize = 16;
const max_clicks: usize = 6;

pub const desc = "Render a local dev server URL (localhost / 127.0.0.1 / [::1]) or workspace HTML file in headless Chromium and look at it: attaches screenshots, and reports console/page errors, failed requests, horizontal overflow, WCAG contrast failures, fonts that fell back, clipped text, crowded tap targets, heading order, broken images, unlabeled controls, and the type sizes, colors and radii in use. Narrow viewports emulate a phone.";

pub const input_schema =
    \\{"type":"object","properties":{"url":{"type":"string","description":"Local dev server URL (http://localhost:PORT, 127.0.0.1, [::1]) or workspace-relative .html/.htm file path."},"viewports":{"type":["array","null"],"items":{"type":"string"},"description":"Optional list of WxH viewports (up to 4), e.g. [\"1440x900\", \"390x844\"]. Under 768 wide emulates a phone. Defaults to [\"1440x900\"]."},"full_page":{"type":["boolean","null"],"description":"Capture the whole page, scrolled through first so lazy and reveal-on-scroll content shows, in up to 4 readable parts per viewport (default false: the first screen)."},"color_scheme":{"type":["string","null"],"enum":["light","dark",null],"description":"prefers-color-scheme to render (default light, whatever the machine uses)."},"click":{"type":["array","null"],"items":{"type":"string"},"description":"Optional CSS selectors (up to 6) to click in order before capture, e.g. to open a menu, tab or dialog."},"hover":{"type":["string","null"],"description":"Optional CSS selector to hover before capture (desktop viewports only)."},"selectors":{"type":["array","null"],"items":{"type":"string"},"description":"Optional CSS selectors (up to 16) to report visibility, bounding rect, and computed typography/color/layout styles for."},"wait_ms":{"type":["integer","null"],"description":"Optional settle wait in milliseconds after load (0..15000, default 500)."},"screenshot":{"type":["boolean","null"],"description":"Attach PNG screenshots for vision inspection (default true)."},"label":{"type":["string","null"],"description":"Optional caption prefix for the screenshots (e.g. \"Before: hero\" or \"After: hero\")."},"timeout_ms":{"type":["integer","null"],"description":"Optional timeout in milliseconds (3000..60000, default 20000)."}},"required":["url"],"additionalProperties":false}
;

pub const spec: schema.ToolSpec = .{
    .name = tool_name,
    .desc = desc,
    .schema = input_schema,
};

/// Whether this session may render at all, whatever its catalog shows now.
pub fn available() bool {
    return !no_local_tools.enabled and !@import("unharnessed_mode.zig").enabled();
}

pub fn catalogExtras() []const schema.ToolSpec {
    if (!available()) return &.{};
    if (no_local_tools.lean and !native_fold.isLoaded(tool_name)) return &.{};
    return &.{spec};
}

const driver_script = @embedFile("web_qa_driver.py");
const audit_script = @embedFile("web_qa_audit.js");

pub const Viewport = struct { w: u32, h: u32 };

pub fn parseViewport(raw: []const u8) ?Viewport {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const sep = std.mem.indexOfAny(u8, trimmed, "xX") orelse return null;
    const w = std.fmt.parseInt(u32, trimmed[0..sep], 10) catch return null;
    const h = std.fmt.parseInt(u32, trimmed[sep + 1 ..], 10) catch return null;
    if (w < 200 or w > 3840 or h < 200 or h > 4000) return null;
    return .{ .w = w, .h = h };
}

pub fn isLoopbackUrl(raw: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, raw, "http://"))
        raw["http://".len..]
    else if (std.mem.startsWith(u8, raw, "https://"))
        raw["https://".len..]
    else
        return false;
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return false;
    const host = if (authority[0] == '[') blk: {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return false;
        break :blk authority[1..close];
    } else authority[0 .. std.mem.indexOfScalar(u8, authority, ':') orelse authority.len];
    if (std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1")) return true;
    return host.len > ".localhost".len and std.ascii.endsWithIgnoreCase(host, ".localhost");
}

pub const Target = union(enum) {
    url: []const u8,
    file: []const u8,
};

pub fn resolveTarget(io: Io, a: Allocator, agent_cwd: ?[]const u8, raw: []const u8) !?Target {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.startsWith(u8, trimmed, "http://") or std.mem.startsWith(u8, trimmed, "https://")) {
        return if (isLoopbackUrl(trimmed)) .{ .url = trimmed } else null;
    }
    if (std.mem.indexOf(u8, trimmed, "://") != null) return null;
    if (!harness_policy.confinedPath(trimmed)) return null;
    if (!(std.ascii.endsWithIgnoreCase(trimmed, ".html") or std.ascii.endsWithIgnoreCase(trimmed, ".htm"))) return null;
    const abs = try codedbpro_paths.sessionAbs(a, io, agent_cwd, trimmed);
    if (!harness_policy.noSymlinkEscape(io, trimmed, agent_cwd)) return null;
    const st = Io.Dir.cwd().statFile(io, abs, .{}) catch return null;
    if (st.kind != .file) return null;
    return .{ .file = abs };
}

fn fail(gpa: Allocator, msg: []const u8) !ToolOutput {
    return .{ .text = try gpa.dupe(u8, msg), .is_error = true };
}

fn readAllWatchdog(io: Io, gpa: Allocator, file: Io.File, budget_ms: u64) ![]u8 {
    const ReaderState = struct {
        io: Io,
        file: Io.File,
        gpa: Allocator,
        fn run(st: @This()) anyerror![]u8 {
            var rbuf: [16 * 1024]u8 = undefined;
            var r = st.file.readerStreaming(st.io, &rbuf);
            return r.interface.allocRemaining(st.gpa, .limited(2 * 1024 * 1024));
        }
    };
    const Done = union(enum) { body: anyerror![]u8, stall: http.WatchdogFired };
    var sel_buf: [2]Done = undefined;
    var sel: Io.Select(Done) = .init(io, &sel_buf);
    sel.concurrent(.body, ReaderState.run, .{ReaderState{ .io = io, .file = file, .gpa = gpa }}) catch return error.StreamStalled;
    sel.concurrent(.stall, http.deadlineStallTask, .{ io, false, budget_ms }) catch {
        const only = sel.await() catch |e| {
            sel.cancelDiscard();
            return e;
        };
        sel.cancelDiscard();
        return only.body;
    };
    const first = sel.await() catch |e| {
        sel.cancelDiscard();
        return e;
    };
    sel.cancelDiscard();
    return switch (first) {
        .body => |b| b,
        .stall => |w| http.watchdogError(w, error.StreamStalled),
    };
}

pub fn execute(ctx: ToolCtx, input: Value) !ToolOutput {
    if (no_local_tools.enabled) return fail(ctx.gpa, no_local_tools.refusal_text);
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    if (@import("hard_policy_context.zig").check(ctx.io, a, ctx.agent_cwd, ctx.hard_policy, "tool.use", tool_name)) |denied| {
        return fail(ctx.gpa, denied);
    }
    if (input != .object) return fail(ctx.gpa, "web_qa requires a JSON object");
    const raw_url = tools.strField(input, "url") orelse return tools.missingArg(ctx.gpa, "url");
    const target = (try resolveTarget(ctx.io, a, ctx.agent_cwd, raw_url)) orelse {
        return fail(ctx.gpa, "web_qa only inspects local dev servers (http://localhost:PORT, 127.0.0.1, [::1]) or existing workspace .html/.htm files; use webfetch for remote URLs.");
    };

    var vp_list: std.ArrayList([2]u32) = .empty;
    if (input.object.get("viewports")) |v| switch (v) {
        .array => |arr| for (arr.items) |item| {
            if (vp_list.items.len >= max_viewports) break;
            if (item == .string) if (parseViewport(item.string)) |vp| try vp_list.append(a, .{ vp.w, vp.h });
        },
        else => {},
    };
    if (vp_list.items.len == 0) try vp_list.append(a, .{ 1440, 900 });

    const selectors = try stringList(a, input.object.get("selectors"), max_selectors);
    const clicks = try stringList(a, input.object.get("click"), max_clicks);
    const scheme = tools.strField(input, "color_scheme") orelse "light";

    const wait_ms: u64 = if (tools.intField(input, "wait_ms")) |raw_w| @intCast(std.math.clamp(raw_w, @as(i64, 0), @as(i64, 15_000))) else 500;
    const timeout_ms: u64 = if (tools.intField(input, "timeout_ms")) |raw_t| @intCast(std.math.clamp(raw_t, @as(i64, min_timeout_ms), @as(i64, max_timeout_ms))) else default_timeout_ms;
    const full_page = tools.json_args.flag(input, "full_page");
    const take_shot = if (input.object.get("screenshot")) |v| (if (v == .bool) v.bool else true) else true;
    const label_prefix = tools.strField(input, "label") orelse "";

    const prog = python_repl.findPython(ctx.io, a) orelse return fail(ctx.gpa, "web_qa requires python3 on PATH");
    var rand: [8]u8 = undefined;
    ctx.io.random(&rand);
    const tmp_base = if (builtin.os.tag == .windows) "C:/Windows/Temp" else "/tmp";
    const pid = @import("proc_identity.zig").selfPid();
    const shot_dir = try std.fmt.allocPrint(a, "{s}/graff-webqa-{d}-{s}", .{ tmp_base, pid, std.fmt.bytesToHex(rand, .lower) });
    try Io.Dir.cwd().createDirPath(ctx.io, shot_dir);
    defer Io.Dir.cwd().deleteTree(ctx.io, shot_dir) catch {};
    @import("macos_exclude.zig").path(ctx.io, shot_dir);
    ctx.io.random(&rand);
    const profile_dir = try std.fmt.allocPrint(a, "{s}/graff-webqa-profile-{d}-{s}", .{ tmp_base, pid, std.fmt.bytesToHex(rand, .lower) });
    try Io.Dir.cwd().createDirPath(ctx.io, profile_dir);
    defer Io.Dir.cwd().deleteTree(ctx.io, profile_dir) catch {};
    @import("macos_exclude.zig").path(ctx.io, profile_dir);

    const cfg_json = try std.json.Stringify.valueAlloc(a, .{
        .target_kind = switch (target) {
            .url => "url",
            .file => "file",
        },
        .target = switch (target) {
            .url => |u| u,
            .file => |f| f,
        },
        .viewports = vp_list.items,
        .selectors = selectors,
        .click = clicks,
        .hover = tools.strField(input, "hover") orelse "",
        .color_scheme = if (std.mem.eql(u8, scheme, "dark")) "dark" else "light",
        .audit_js = @as([]const u8, audit_script),
        .wait_ms = wait_ms,
        .full_page = full_page,
        .screenshot = take_shot,
        .timeout_ms = timeout_ms,
        .shot_dir = shot_dir,
        .profile_dir = profile_dir,
    }, .{});

    var child = std.process.spawn(ctx.io, .{
        .argv = &.{ prog, "-u", "-c", driver_script },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .environ_map = @import("tool_env.zig").get(),
        .pgid = mcp_stdio.child_pgid,
    }) catch |err| {
        return .{ .text = try std.fmt.allocPrint(ctx.gpa, "web_qa failed to launch driver: {t}", .{err}), .is_error = true };
    };
    defer mcp_stdio.stopChild(ctx.io, &child);

    {
        var wbuf: [4096]u8 = undefined;
        var w = child.stdin.?.writerStreaming(ctx.io, &wbuf);
        w.interface.writeAll(cfg_json) catch return fail(ctx.gpa, "web_qa driver stdin closed early");
        w.interface.flush() catch return fail(ctx.gpa, "web_qa driver stdin flush failed");
        child.stdin.?.close(ctx.io);
        child.stdin = null;
    }

    const raw_out = readAllWatchdog(ctx.io, ctx.gpa, child.stdout.?, timeout_ms + 4_000) catch |err| return switch (err) {
        error.Canceled, error.Interrupted => .{ .text = try ctx.gpa.dupe(u8, "web_qa cancelled"), .is_error = true, .cancelled = true },
        error.StreamStalled => fail(ctx.gpa, "web_qa timed out waiting for headless Chromium"),
        else => fail(ctx.gpa, "web_qa driver exited without output"),
    };
    defer ctx.gpa.free(raw_out);

    const parsed = std.json.parseFromSliceLeaky(Value, a, std.mem.trim(u8, raw_out, " \t\r\n"), .{}) catch {
        return fail(ctx.gpa, "web_qa driver returned invalid JSON");
    };
    if (parsed != .object) return fail(ctx.gpa, "web_qa driver returned malformed response");
    const ok = if (parsed.object.get("ok")) |v| v == .bool and v.bool else false;
    if (!ok) {
        const msg = if (parsed.object.get("error")) |e| (if (e == .string) e.string else "web_qa failed") else "web_qa failed";
        return fail(ctx.gpa, msg);
    }

    return formatAndStage(ctx, a, raw_url, label_prefix, parsed.object);
}

/// Whether this call would act on the page, not only render it. The gate in
/// agent_tool_gate.zig treats that like any other action (ADR 0422).
pub fn actsOnPage(call: tools.ToolCall) bool {
    if (!std.mem.eql(u8, call.name, tool_name) or call.input != .object) return false;
    const v = call.input.object.get("click") orelse return false;
    return v == .array and v.array.items.len > 0;
}

/// The non-empty strings of a JSON array argument, at most `max` of them.
fn stringList(a: Allocator, value: ?Value, max: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (value) |v| if (v == .array) for (v.array.items) |item| {
        if (out.items.len >= max) break;
        if (item == .string and item.string.len > 0) try out.append(a, item.string);
    };
    return out.items;
}

fn formatAndStage(ctx: ToolCtx, a: Allocator, raw_url: []const u8, label_prefix: []const u8, result: std.json.ObjectMap) !ToolOutput {
    const vps = switch (result.get("viewports") orelse .null) {
        .array => |arr| arr.items,
        else => return fail(ctx.gpa, "web_qa returned no viewport results"),
    };
    var aw: Io.Writer.Allocating = .init(ctx.gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    const scheme = if (vps.len > 0 and vps[0] == .object) tools.strField(vps[0], "colorScheme") orelse "light" else "light";
    try w.print("web_qa report for {s} ({d} viewport(s), {s} color scheme)\n", .{ raw_url, vps.len, scheme });
    if (result.get("sandboxed")) |v| if (v == .bool and !v.bool)
        try w.writeAll("Chrome ran without its own sandbox: this machine gives it none (root, or most containers).\n");

    var report: @import("web_qa_report.zig").Report = .{ .w = w, .arena = a };
    for (vps) |vp_val| {
        if (vp_val != .object) continue;
        try report.viewport(vp_val.object);
        const vp_name = tools.strField(vp_val, "viewport") orelse "?";
        const shots = try stringList(a, vp_val.object.get("screenshots"), 16);
        for (shots, 1..) |path, part| {
            const st = Io.Dir.cwd().statFile(ctx.io, path, .{}) catch continue;
            const base = if (label_prefix.len == 0)
                try std.fmt.allocPrint(a, "web_qa {s} {s}", .{ vp_name, raw_url })
            else if (vps.len > 1)
                try std.fmt.allocPrint(a, "{s} ({s})", .{ label_prefix, vp_name })
            else
                label_prefix;
            const label = if (shots.len > 1) try std.fmt.allocPrint(a, "{s}, part {d} of {d}", .{ base, part, shots.len }) else base;
            if (try read_image.stage(ctx.gpa, ctx.io, ctx, path, label, st.size)) |staged| {
                defer ctx.gpa.free(staged.text);
                try w.print("Screenshot ({s}): {s}\n", .{ label, staged.text });
            }
        }
    }
    return .{ .text = try aw.toOwnedSlice() };
}

const testing = std.testing;

test "web_qa: isLoopbackUrl allows only loopback origins and rejects remote hosts" {
    try testing.expect(isLoopbackUrl("http://localhost:3000"));
    try testing.expect(isLoopbackUrl("http://127.0.0.1:5173/dashboard"));
    try testing.expect(isLoopbackUrl("https://[::1]:8443/app"));
    try testing.expect(isLoopbackUrl("http://demo.localhost:4000/"));
    try testing.expect(!isLoopbackUrl("https://example.com"));
    try testing.expect(!isLoopbackUrl("http://localhost@evil.com:3000"));
    try testing.expect(!isLoopbackUrl("file:///etc/passwd"));
}

test "web_qa: parseViewport validates bounds and syntax" {
    const d = parseViewport("1440x900").?;
    try testing.expectEqual(@as(u32, 1440), d.w);
    try testing.expectEqual(@as(u32, 900), d.h);
    const m = parseViewport(" 390X844 ").?;
    try testing.expectEqual(@as(u32, 390), m.w);
    try testing.expectEqual(@as(u32, 844), m.h);
    try testing.expect(parseViewport("10x10") == null);
    try testing.expect(parseViewport("bad") == null);
}

test "web_qa: resolveTarget confines HTML files and refuses traversal or remote URLs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "<h1>Hi</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "nope" });
    const cwd = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    const hit = (try resolveTarget(io, a, cwd, "index.html")).?;
    try testing.expect(hit == .file);
    try testing.expect(std.mem.endsWith(u8, hit.file, "index.html"));
    try testing.expect((try resolveTarget(io, a, cwd, "secret.txt")) == null);
    try testing.expect((try resolveTarget(io, a, cwd, "../index.html")) == null);
    try testing.expect((try resolveTarget(io, a, cwd, "https://example.com")) == null);
    const url_hit = (try resolveTarget(io, a, cwd, "http://localhost:3000")).?;
    try testing.expect(url_hit == .url);
}

test "web_qa: folded registration and live local HTML audit with overflow, console error, styles, and screenshot" {
    try testing.expect(native_fold.isFolded(tool_name));
    try testing.expect(no_local_tools.isLocalTool(tool_name));

    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (python_repl.findPython(io, a) == null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const html =
        \\<!doctype html><html><head><title>QA Fixture</title><meta name="viewport" content="width=device-width">
        \\<style>body{margin:0;font-family:sans-serif}h1{font-size:32px;color:rgb(232,163,61)}h2{font-family:"Graff Missing Face",serif}.wide{width:900px;height:40px}</style>
        \\</head><body><h1>Hero Title</h1><h2>Face</h2><div class="wide">overflow</div>
        \\<button onclick="document.title='Clicked'">Go</button>
        \\<script>console.error("qa-boom");</script></body></html>
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.html", .data = html });
    const cwd = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    var reg = @import("mcp.zig").Registry.empty(testing.allocator, io);
    defer reg.deinit();
    var sink: @import("image_inbox.zig").Sink = .{};
    var ctx: ToolCtx = undefined;
    ctx.gpa = testing.allocator;
    ctx.io = io;
    ctx.agent_cwd = cwd;
    ctx.registry = &reg;
    ctx.image_sink = &sink;
    ctx.call_seq = 0;
    ctx.hard_policy = null;
    ctx.provider = .{ .id = "test", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-5", .context = 100000 };

    const input = try std.json.parseFromSliceLeaky(Value, a, "{\"url\":\"fixture.html\",\"viewports\":[\"390x600\"],\"selectors\":[\"h1\",\"a[[\"],\"click\":[\"button\"],\"wait_ms\":100,\"label\":\"After: qa\"}", .{});
    const out = try execute(ctx, input);
    defer testing.allocator.free(out.text);
    if (out.is_error and std.mem.indexOf(u8, out.text, "No Chromium/Chrome executable found") != null) {
        return error.SkipZigTest;
    }
    try testing.expect(!out.is_error);
    try testing.expect(std.mem.indexOf(u8, out.text, "Title: Clicked") != null); // the click ran before the audit
    try testing.expect(std.mem.indexOf(u8, out.text, "light color scheme") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "h1 \"Hero Title\" 2.") != null); // orange on white, large text
    try testing.expect(std.mem.indexOf(u8, out.text, "h2 asks for \"Graff Missing Face\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "`a[[`: not a usable selector") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "horizontal_overflow=YES") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "qa-boom") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "32px") != null);
    try testing.expect(!sink.isEmptyLocked(io));
    var buf: [@import("image_inbox.zig").cap]@import("vision.zig").PendingImage = undefined;
    const imgs = sink.drainLocked(io, true, &buf);
    try testing.expectEqual(@as(usize, 1), imgs.len);
    try testing.expectEqualStrings("After: qa", imgs[0].label);
}

test "web_qa: a long page is captured in readable parts, a phone needs a viewport tag (ADR 0422)" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (python_repl.findPython(io, a) == null) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "long.html", .data = "<!doctype html><title>Long</title><body style='margin:0'><h1>Top</h1><div style='height:5200px'></div><p>End</p>" });
    var reg = @import("mcp.zig").Registry.empty(testing.allocator, io);
    defer reg.deinit();
    var sink: @import("image_inbox.zig").Sink = .{};
    var ctx: ToolCtx = undefined;
    ctx.gpa = testing.allocator;
    ctx.io = io;
    ctx.agent_cwd = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    ctx.registry = &reg;
    ctx.image_sink = &sink;
    ctx.call_seq = 0;
    ctx.hard_policy = null;
    ctx.provider = .{ .id = "test", .kind = .responses, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-5", .context = 100000 };
    const input = try std.json.parseFromSliceLeaky(Value, a, "{\"url\":\"long.html\",\"viewports\":[\"1440x900\",\"390x844\"],\"full_page\":true,\"wait_ms\":0}", .{});
    const out = try execute(ctx, input);
    defer testing.allocator.free(out.text);
    if (out.is_error and std.mem.indexOf(u8, out.text, "No Chromium/Chrome executable found") != null) return error.SkipZigTest;
    try testing.expect(!out.is_error);
    try testing.expect(std.mem.indexOf(u8, out.text, "part 1 of 3") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "No <meta name=\"viewport\"") != null);
    var buf: [@import("image_inbox.zig").cap]@import("vision.zig").PendingImage = undefined;
    try testing.expect(sink.drainLocked(io, true, &buf).len >= 6);
}
