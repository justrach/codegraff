//! One model-only suggestion after a successful native edit. Discovery reads
//! fixed manifest names, never launches a process, and can only select literals.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const tools = @import("tools.zig");
const paths = @import("codedbpro_paths.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const eq = std.mem.eql;
const max_depth = 8;
const max_bytes = 64 * 1024;

pub const marker = "Project checks (not run):";

pub fn append(agent: *Agent, calls: []const tools.ToolCall, results: []tools.ExecResult) void {
    const left = &agent.health.project_probes_left;
    if (left.* == 0 or agent.eval_cmd != null or agent.review_mode or agent.read_only or
        @import("main.zig").plan_mode or @import("no_local_tools.zig").enabled or
        @import("unharnessed_mode.zig").enabled() or calls.len != results.len) return;
    // A workspace switch in the same batch could change the meaning of a path.
    for (calls) |call| if (eq(u8, call.name, "workspace")) return;
    for (calls, results) |call, *result| {
        if (left.* == 0) return;
        if (result.is_error or result.not_started or result.pending or result.cancelled or !call.args_ok) continue;
        if (!eq(u8, call.name, "write_file") and !eq(u8, call.name, "edit_file")) continue;
        const raw = tools.strField(call.input, "path") orelse continue;
        if (raw.len == 0 or raw.len > std.fs.max_path_bytes or std.mem.indexOfScalar(u8, raw, 0) != null) continue;
        const kind = language(raw) orelse continue;
        left.* -= 1;
        var scratch = std.heap.ArenaAllocator.init(agent.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const io = agent.io;
        const path = paths.normalizeInCwd(io, agent.agent_cwd, raw, false);
        if (std.fs.path.isAbsolute(path)) continue;
        const root_path = paths.sessionAbs(a, io, agent.agent_cwd, ".") catch return;
        if (!std.fs.path.isAbsolute(root_path)) return;
        const root = Io.Dir.openDirAbsolute(io, root_path, .{ .follow_symlinks = false }) catch return;
        defer root.close(io);
        var policy = @import("hard_policy.zig").loadAt(io, a, root);
        policy.ceiling = agent.hard_policy;
        for ([_]Str{ "read_file", "shell" }) |name| {
            if (@import("hard_policy_gate.zig").callDenial(policy, a, name, agent.registry) != null) return;
        }
        const hint = discover(a, io, root, path, kind) orelse continue;
        result.text = std.fmt.allocPrint(agent.historyAlloc(), "{s}\n\n" ++ marker ++ " {s} Review first; use normal approvals{s}.", .{
            result.text, hint.commands, if (hint.nested) " in the nearest project root" else "",
        }) catch return;
        left.* = 0;
        return;
    }
}

const Language = enum { js, zig, python, rust, go };

fn oneOf(value: Str, candidates: []const Str) bool {
    for (candidates) |name| if (eq(u8, value, name)) return true;
    return false;
}

fn language(path: Str) ?Language {
    const name = std.fs.path.basename(path);
    const ext = std.fs.path.extension(name);
    if (oneOf(ext, &.{ ".js", ".jsx", ".cjs", ".mjs", ".ts", ".tsx", ".mts", ".cts", ".vue", ".svelte" }) or
        oneOf(name, &.{ "package.json", "tsconfig.json", "jsconfig.json" })) return .js;
    if (eq(u8, ext, ".zig") or eq(u8, name, "build.zig.zon")) return .zig;
    if (oneOf(ext, &.{ ".py", ".pyi" }) or oneOf(name, &.{ "pyproject.toml", "pytest.ini", ".pytest.ini", "ruff.toml", ".ruff.toml" })) return .python;
    if (eq(u8, ext, ".rs") or eq(u8, name, "Cargo.toml")) return .rust;
    if (eq(u8, ext, ".go") or eq(u8, name, "go.mod")) return .go;
    return null;
}

const Hint = struct { commands: Str, nested: bool };

/// Open each directory relative to its parent, then search back toward the
/// selected workspace. Never skip an unreadable or linked package boundary
/// and accidentally suggest a different project's checks.
fn discover(a: Allocator, io: Io, root: Io.Dir, path: Str, kind: Language) ?Hint {
    if (@import("builtin").os.tag != .windows and std.mem.indexOfScalar(u8, path, '\\') != null) return null;
    if (std.mem.indexOfScalar(u8, path, ':') != null) return null;
    var dirs: [max_depth + 1]Io.Dir = undefined;
    dirs[0] = root;
    var depth: usize = 0;
    defer for (dirs[1..][0..depth]) |dir| dir.close(io);
    var parts = std.mem.tokenizeAny(u8, std.fs.path.dirname(path) orelse "", "/\\");
    while (parts.next()) |part| {
        if (eq(u8, part, ".")) continue;
        if (depth == max_depth or part[0] == '.' or oneOf(part, &.{ "node_modules", "vendor", "target", "zig-out", "__pycache__", "venv" })) return null;
        dirs[depth + 1] = dirs[depth].openDir(io, part, .{ .follow_symlinks = false }) catch return null;
        depth += 1;
    }
    const edited = dirs[depth].statFile(io, std.fs.path.basename(path), .{ .follow_symlinks = false }) catch return null;
    if (edited.kind != .file) return null;
    const names: []const Str = switch (kind) {
        .js => &.{"package.json"},
        .zig => &.{"build.zig"},
        .python => &.{ "pytest.ini", ".pytest.ini", "pyproject.toml", "ruff.toml", ".ruff.toml" },
        .rust => &.{"Cargo.toml"},
        .go => &.{"go.mod"},
    };
    var i = depth + 1;
    while (i != 0) {
        i -= 1;
        const dir = dirs[i];
        for (names) |name| {
            const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return null,
            };
            if (stat.kind != .file or stat.size == 0 or stat.size > max_bytes) return null;
            const data = readManifest(a, io, dir, name) orelse return null;
            const commands: ?Str = switch (kind) {
                .js => jsChecks(a, io, dir, data),
                .zig => zigChecks(data),
                .python => pythonChecks(name, data),
                .rust => if (hasLine(data, &.{ "[package]", "[workspace]" })) "`cargo test`" else null,
                .go => if (hasModule(data)) "`go test ./...`" else null,
            };
            return .{ .commands = commands orelse return null, .nested = i != 0 };
        }
    }
    return null;
}

fn readManifest(a: Allocator, io: Io, dir: Io.Dir, name: Str) ?[:0]const u8 {
    const file = dir.openFile(io, name, .{ .follow_symlinks = false }) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file or stat.size == 0 or stat.size > max_bytes) return null;
    const bytes = a.allocSentinel(u8, @intCast(stat.size), 0) catch return null;
    if ((file.readPositionalAll(io, bytes, 0) catch return null) != bytes.len) return null;
    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return null;
    return bytes;
}

fn hasModule(data: Str) bool {
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        if (eq(u8, words.next() orelse continue, "module") and words.next() != null) return true;
    }
    return false;
}

fn hasLine(data: Str, keys: []const Str) bool {
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| if (oneOf(std.mem.trim(u8, line, " \t\r"), keys)) return true;
    return false;
}

fn pythonChecks(name: Str, data: Str) ?Str {
    if (oneOf(name, &.{ "ruff.toml", ".ruff.toml" })) return "`ruff check .`";
    if (!eq(u8, name, "pyproject.toml")) return if (hasLine(data, &.{"[pytest]"})) "`python -m pytest`" else null;
    const tests = hasLine(data, &.{ "[tool.pytest.ini_options]", "[tool.pytest]" });
    const lint = hasLine(data, &.{ "[tool.ruff]", "[tool.ruff.lint]" });
    if (tests) return if (lint) "`python -m pytest`, `ruff check .`" else "`python -m pytest`";
    return if (lint) "`ruff check .`" else null;
}

/// Don't mistake comments, an addTest artifact or arbitrary strings for an
/// exposed `test` step. A plain build file need not define any named steps.
fn zigChecks(data: [:0]const u8) ?Str {
    var tokens = std.zig.Tokenizer.init(data);
    var prev = [_]Str{ "", "", "" };
    var build = false;
    var tests = false;
    while (true) {
        const token = tokens.next();
        if (token.tag == .eof) break;
        if (token.tag == .invalid) return null;
        const word = data[token.loc.start..token.loc.end];
        if (eq(u8, prev[2], "fn") and eq(u8, word, "build")) build = true;
        if (eq(u8, prev[0], ".") and eq(u8, prev[1], "step") and eq(u8, prev[2], "(") and eq(u8, word, "\"test\"")) tests = true;
        prev = .{ prev[1], prev[2], word };
    }
    if (!build) return null;
    return if (tests) "`zig build test`" else "`zig build`";
}

const Package = struct {
    packageManager: ?Str = null,
    scripts: struct {
        @"test": ?Str = null,
        lint: ?Str = null,
        build: ?Str = null,
        typecheck: ?Str = null,
        check: ?Str = null,
    },
};

fn manager(io: Io, dir: Io.Dir, declared: ?Str) ?Str {
    if (declared) |value| {
        inline for (.{ "npm", "pnpm", "yarn", "bun" }) |name| {
            if (std.mem.startsWith(u8, value, name ++ "@")) return name;
        }
        return null;
    }
    var found: ?Str = null;
    for ([_]Str{ "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock", "bun.lockb" }, [_]Str{ "npm", "pnpm", "yarn", "bun", "bun" }) |lock, name| {
        const st = dir.statFile(io, lock, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return null,
        };
        if (st.kind != .file or (found != null and !eq(u8, found.?, name))) return null;
        found = name;
    }
    return found orelse "npm";
}

fn jsChecks(a: Allocator, io: Io, dir: Io.Dir, data: Str) ?Str {
    const pkg = std.json.parseFromSliceLeaky(Package, a, data, .{ .ignore_unknown_fields = true }) catch return null;
    const runner = manager(io, dir, pkg.packageManager) orelse return null;
    var buf: [96]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var count: usize = 0;
    inline for (.{ "test", "lint", "build", "typecheck", "check" }) |name| {
        if (@field(pkg.scripts, name)) |script| {
            const cmd = std.mem.trim(u8, script, " \r\n\t");
            if (count < 3 and cmd.len > 0 and !eq(u8, cmd, "echo \"Error: no test specified\" && exit 1")) {
                if (count > 0) w.writeAll(", ") catch return null;
                if (eq(u8, name, "test") and eq(u8, runner, "npm")) {
                    w.writeAll("`npm test`") catch return null;
                } else w.print("`{s} run " ++ name ++ "`", .{runner}) catch return null;
                count += 1;
            }
        }
    }
    if (count == 0) return null;
    return a.dupe(u8, w.buffered()) catch null;
}
