//! Synthetic local files only. No project command, shell or provider is used.
const std = @import("std");
const checks = @import("project_checks.zig");
const health = @import("task_health.zig");
const Agent = @import("agent.zig").Agent;
const tools = @import("tools.zig");
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const Str = []const u8;
const ok: tools.ExecResult = .{ .text = "saved", .is_error = false };

fn fixture(a: std.mem.Allocator, dir: std.Io.Dir) !Agent {
    return .{
        .gpa = std.testing.allocator,
        .arena = a,
        .io = io,
        .client = undefined,
        .provider = undefined,
        .messages = .init(a),
        .sub = false,
        .label = "fixture",
        .out = null,
        .agent_cwd = try dir.realPathFileAlloc(io, ".", a),
    };
}

fn write(dir: std.Io.Dir, path: Str, data: Str) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

fn call(a: std.mem.Allocator, name: Str, path: Str) !tools.ToolCall {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "path", .{ .string = path });
    return .{ .name = name, .id = "fixture", .input = .{ .object = obj } };
}

fn apply(agent: *Agent, name: Str, path: Str, result: tools.ExecResult) !Str {
    var results = [_]tools.ExecResult{result};
    checks.append(agent, &.{try call(agent.arena, name, path)}, &results);
    return results[0].text;
}

fn expectCheck(dir: std.Io.Dir, path: Str, expected: ?Str) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var agent = try fixture(arena.allocator(), dir);
    const text = try apply(&agent, "edit_file", path, ok);
    if (expected) |commands| {
        try equal(try std.fmt.allocPrint(agent.arena, "saved\n\nProject checks (not run): {s} Review first; use normal approvals.", .{commands}), text);
    } else try equal("saved", text);
}

test "project checks: only literal commands from real JS scripts, declared manager wins, no metadata" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(tmp.dir, "src/private.tsx", "");
    try write(tmp.dir, "yarn.lock", "");
    try write(tmp.dir, "package.json",
        \\{"name":"private","packageManager":"pnpm@9-private","scripts":{"test":"secret test command","lint":"private\nmetadata","build":"private","check":"extra","postinstall":"private"}}
    );
    try expectCheck(tmp.dir, "src/private.tsx", "`pnpm run test`, `pnpm run lint`, `pnpm run build`");
    try write(tmp.dir, "package.json",
        \\{"scripts":{"test":"echo \"Error: no test specified\" && exit 1","lint":" \t","typecheck":"tsc"}}
    );
    try expectCheck(tmp.dir, "package.json", "`yarn run typecheck`");
    try write(tmp.dir, "pnpm-lock.yaml", "");
    try expectCheck(tmp.dir, "src/private.tsx", null);
}

test "project checks: malformed, unrelated, blank and oversized manifests are quiet" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(tmp.dir, "index.js", "");
    try write(tmp.dir, "Cargo.toml", "[package]");
    try expectCheck(tmp.dir, "index.js", null);
    for ([_]Str{
        "not JSON", "[]", "{}", "{\"test\":\"foo\"}", "{\"scripts\":{\"test\":0}}",
        \\{"scripts":{"test":"","test:custom":"foo","start":"foo"}}
        ,
        \\{"scripts":{"test":"foo","test":"bar"}}
        ,
        \\{"packageManager":"unknown@1","scripts":{"build":"foo"}}
        ,
    }) |bad| {
        try write(tmp.dir, "package.json", bad);
        try expectCheck(tmp.dir, "index.js", null);
    }
    const big = try std.testing.allocator.alloc(u8, 65537);
    defer std.testing.allocator.free(big);
    @memset(big, ' ');
    const json = "{\"scripts\":{\"test\":\"foo\"}}";
    @memcpy(big[0..json.len], json);
    try write(tmp.dir, "package.json", big);
    try expectCheck(tmp.dir, "index.js", null);
}

test "project checks: language-specific evidence in mixed roots; no speculative Zig or Python test target" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "src/app.rs", "src/app.go", "src/app.zig", "src/app.py", "README.md" }) |path| try write(tmp.dir, path, "");
    try write(tmp.dir, "Cargo.toml", "[workspace]\n");
    try write(tmp.dir, "go.mod", "module fixture\n");
    try write(tmp.dir, "build.zig", "pub fn build() void {} // b.step(\"test\", \"ignore\")\n");
    try write(tmp.dir, "pyproject.toml", "[project]\nname = 'example'\n");
    try expectCheck(tmp.dir, "src/app.rs", "`cargo test`");
    try expectCheck(tmp.dir, "src/app.go", "`go test ./...`");
    try expectCheck(tmp.dir, "src/app.zig", "`zig build`");
    try expectCheck(tmp.dir, "src/app.py", null);
    try expectCheck(tmp.dir, "README.md", null);
    try write(tmp.dir, "build.zig", "pub fn build(b: *std.Build) void { _ = b.step(\n\"test\", \"fixture\"); }\n");
    try write(tmp.dir, "pyproject.toml", "[tool.pytest.ini_options]\n[tool.ruff.lint]\n");
    try expectCheck(tmp.dir, "./src/app.zig", "`zig build test`");
    try expectCheck(tmp.dir, "src/app.py", "`python -m pytest`, `ruff check .`");
}

test "project checks: nearest package wins, blocked boundaries and unsupported paths don't fall through" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var agent = try fixture(arena.allocator(), tmp.dir);
    try write(tmp.dir, "package.json", "{\"scripts\":{\"test\":\"foo\"}}");
    try write(tmp.dir, "private/src/main.ts", "");
    try write(tmp.dir, "private/package.json", "{\"scripts\":{\"lint\":\"foo\"}}");
    const absolute = try std.fs.path.join(agent.arena, &.{ agent.agent_cwd.?, "private/src/main.ts" });
    try equal("saved\n\nProject checks (not run): `npm run lint` Review first; use normal approvals in the nearest project root.", try apply(&agent, "write_file", absolute, ok));
    try write(tmp.dir, "private/package.json", "{}");
    try expectCheck(tmp.dir, "private/src/main.ts", null);
    for ([_]Str{ "vendor/example.ts", "node_modules/example.ts", "a/b/c/d/e/f/g/h/i/a.ts" }) |path| {
        try write(tmp.dir, path, "");
        try expectCheck(tmp.dir, path, null);
    }
    try expectCheck(tmp.dir, "private/../package.json", null);
}

test "project checks: manifest, edited file and parent symlinks are never followed" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try write(tmp.dir, "package.json", "{\"scripts\":{\"test\":\"foo\"}}");
    try write(tmp.dir, "src/a.ts", "");
    try tmp.dir.symLink(io, "src", "alias", .{ .is_directory = true });
    try tmp.dir.symLink(io, "src/a.ts", "alias.ts", .{});
    try expectCheck(tmp.dir, "alias/a.ts", null);
    try expectCheck(tmp.dir, "alias.ts", null);
    try tmp.dir.symLink(io, "../package.json", "src/package.json", .{});
    try expectCheck(tmp.dir, "src/a.ts", null);
}

test "project checks: one delivery per turn, not proof, aligned to first successful native edit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var agent = try fixture(a, tmp.dir);
    try write(tmp.dir, "package.json", "{\"scripts\":{\"test\":\"foo\"}}");
    try write(tmp.dir, "app.js", "");
    const calls = [_]tools.ToolCall{ try call(a, "edit_file", "app.js"), try call(a, "write_file", "app.js"), try call(a, "edit_file", "app.js") };
    var results = [_]tools.ExecResult{ .{ .text = "denied", .is_error = true }, ok, ok };
    health.observe(&agent, &calls, &results);
    const receipt = health.summary(&agent);
    checks.append(&agent, &calls, &results);
    try equal("denied", results[0].text);
    try equal("saved\n\nProject checks (not run): `npm test` Review first; use normal approvals.", results[1].text);
    try equal("saved", results[2].text);
    try std.testing.expectEqualDeep(receipt, health.summary(&agent));
    try expect(receipt.verification == .unverified and !agent.eval_verified and agent.messages.items.len == 0);
    agent.tool_repeat.carryOver();
    health.beginTurn(&agent);
    try equal("saved", try apply(&agent, "edit_file", "app.js", ok));
    agent.tool_repeat.reset();
    health.beginTurn(&agent);
    try equal(results[1].text, try apply(&agent, "edit_file", "app.js", ok));
}

test "project checks: no eval override, denied policies, non-native tools or non-terminal edits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var agent = try fixture(arena.allocator(), tmp.dir);
    try write(tmp.dir, "go.mod", "module example");
    for ([_]Str{ "shell", "read_file", "mcp__fixture__edit", "rlm" }) |name| try equal("saved", try apply(&agent, name, "go.mod", ok));
    inline for (.{ "is_error", "not_started", "cancelled", "pending" }) |field| {
        var result = ok;
        @field(result, field) = true;
        try equal("saved", try apply(&agent, "edit_file", "go.mod", result));
    }
    agent.eval_cmd = "fixture";
    try equal("saved", try apply(&agent, "edit_file", "go.mod", ok));
    agent.eval_cmd = null;
    agent.review_mode = true;
    try equal("saved", try apply(&agent, "edit_file", "go.mod", ok));
    agent.review_mode = false;
    agent.read_only = true;
    try equal("saved", try apply(&agent, "edit_file", "go.mod", ok));
    agent.read_only = false;
    {
        const main = @import("main.zig");
        const saved = main.plan_mode;
        defer main.plan_mode = saved;
        main.plan_mode = true;
        try equal("saved", try apply(&agent, "edit_file", "go.mod", ok));
    }
    try expect(agent.health.project_probes_left == 4);
    for ([_]Str{ "read_file", "bash" }) |name| {
        const ceiling = @import("hard_policy.zig").Document{ .statements = &.{.{ .action = "tool.use", .resource = name, .effect = .deny }} };
        agent.hard_policy = &ceiling;
        try equal("saved", try apply(&agent, "edit_file", "go.mod", ok));
    }
    agent.hard_policy = null;
    try expect(std.mem.indexOf(u8, try apply(&agent, "edit_file", "go.mod", ok), "go test ./...") != null);
}
