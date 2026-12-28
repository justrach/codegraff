//! The table of every flag `graff` accepts on argv (ADR 0374). args.parse
//! looks each `-…` argument up here before it dispatches, so a flag that is
//! not in this table is an unknown flag, and the drift test in
//! cli_flags_tests.zig can hold `--help` and `--schema` to the same list.
//!
//! `--name=value` is accepted for every value-taking flag: `split` cuts once
//! at the first `=`, so the value may itself contain `=`. A flag that takes
//! no value refuses `=value`, except the two whose value is optional and only
//! ever given inline (`--orchestrator[=off|auto|on]`, `--unharnessed[=on|off]`).
const std = @import("std");

pub const Arg = enum {
    /// A switch: `--yolo`. `--yolo=1` is refused.
    none,
    /// `--model x` or `--model=x`.
    value,
    /// A bare switch, or `--flag=value` (never a separate argument).
    inline_optional,
};

pub const Flag = struct {
    /// The canonical spelling; args.parse dispatches on it.
    name: []const u8,
    /// Other spellings of the same flag (`-w`, `-h`, `--no-rlm`).
    aliases: []const []const u8 = &.{},
    arg: Arg = .none,
    /// The commands (positionals[0]) this flag belongs to. Empty: global.
    /// Given without one of them, the flag is refused (`misplaced`).
    owners: []const []const u8 = &.{},
};

pub const table = [_]Flag{
    .{ .name = "--yolo" },
    .{ .name = "--safe" },
    .{ .name = "--no-lean" },
    .{ .name = "--lean" },
    .{ .name = "--worktree", .aliases = &.{"-w"}, .arg = .value },
    .{ .name = "--experiment", .arg = .value },
    .{ .name = "--add-dir", .arg = .value },
    .{ .name = "--context-limit", .arg = .value },
    .{ .name = "--goal", .arg = .value },
    .{ .name = "--eval", .arg = .value },
    .{ .name = "--until", .arg = .value },
    .{ .name = "--niche", .arg = .value },
    .{ .name = "--output-schema", .arg = .value },
    .{ .name = "--no-telemetry" },
    .{ .name = "--learning-privacy", .arg = .value },
    .{ .name = "--timing" },
    .{ .name = "--cost" },
    .{ .name = "--json" },
    .{ .name = "--compat", .owners = &.{"doctor"} },
    .{ .name = "--output-format", .arg = .value },
    .{ .name = "--max-tool-calls", .arg = .value },
    .{ .name = "--compact-at", .arg = .value },
    .{ .name = "--max-run-tool-calls", .arg = .value },
    .{ .name = "--max-model-calls", .arg = .value },
    .{ .name = "--max-model-attempts", .arg = .value },
    .{ .name = "--credit-budget", .arg = .value },
    .{ .name = "--no-model-resends" },
    .{ .name = "--dedupe-tool-calls" },
    .{ .name = "--no-local-tools" },
    .{ .name = "--clock-sleep" },
    .{ .name = "--agent-board" },
    .{ .name = "--async-compact" },
    .{ .name = "--rlm" },
    .{ .name = "--old", .aliases = &.{"--no-rlm"} },
    .{ .name = "--orchestrator", .arg = .inline_optional },
    .{ .name = "--no-orchestrator" },
    .{ .name = "--unharnessed", .arg = .inline_optional },
    .{ .name = "--no-unharnessed" },
    .{ .name = "--no-autocommit" },
    .{ .name = "--schema" },
    .{ .name = "--refresh", .owners = &.{ "login", "models", "refresh" } },
    .{ .name = "--help", .aliases = &.{"-h"} },
    .{ .name = "--version", .aliases = &.{"-V"} },
    .{ .name = "--selftest-spinner" },
    .{ .name = "--selftest-markdown" },
    .{ .name = "--print", .aliases = &.{"-p"} },
    .{ .name = "--force", .owners = &.{"update"} },
    .{ .name = "--check", .owners = &.{ "update", "lsp" } },
    .{ .name = "--beta", .owners = &.{"update"} },
    .{ .name = "--resume", .arg = .value },
    .{ .name = "--branch", .arg = .value },
    .{ .name = "--session-id", .arg = .value },
    .{ .name = "--continue", .aliases = &.{"-c"} },
    .{ .name = "--no-resume" },
    .{ .name = "--new" },
    .{ .name = "--model", .arg = .value },
    .{ .name = "--service-tier", .arg = .value },
    .{ .name = "--subagent-provider", .arg = .value },
    .{ .name = "--subagent-model", .arg = .value },
    .{ .name = "--allow-cross-provider-subagents" },
    .{ .name = "--no-subagent-tier" },
    .{ .name = "--system-prompt", .arg = .value },
    .{ .name = "--append-system-prompt", .arg = .value },
    .{ .name = "--host", .arg = .value, .owners = &.{"serve"} },
    .{ .name = "--port", .arg = .value, .owners = &.{"serve"} },
    .{ .name = "--token", .arg = .value, .owners = &.{"serve"} },
    .{ .name = "--name", .arg = .value, .owners = &.{"remote-control"} },
};

pub const Split = struct {
    /// What the user typed before any `=` (`--model`, `-p`).
    name: []const u8,
    /// The text after the first `=` of a `--long=value`; null when absent.
    value: ?[]const u8 = null,
};

/// `--name=value` → name and value, cut at the first `=`. Short flags and
/// anything without `=` come back whole.
pub fn split(arg: []const u8) Split {
    if (!std.mem.startsWith(u8, arg, "--")) return .{ .name = arg };
    const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return .{ .name = arg };
    return .{ .name = arg[0..eq], .value = arg[eq + 1 ..] };
}

pub fn find(name: []const u8) ?Flag {
    for (table) |f| {
        if (std.mem.eql(u8, f.name, name)) return f;
        for (f.aliases) |a| if (std.mem.eql(u8, a, name)) return f;
    }
    return null;
}

/// True when `--flag=value` was given to a flag that takes no value.
pub fn refusesInline(f: Flag, s: Split) bool {
    return s.value != null and f.arg == .none;
}

/// The value of a `.value` flag: the inline `=value`, else the next argv
/// entry (consumed from `it`). Null, including for an empty `--flag=`, means
/// the value is missing.
pub fn value(s: Split, it: anytype) ?[]const u8 {
    if (s.value) |v| return if (v.len == 0) null else v;
    return it.next();
}

/// `text` as a decimal T within [min, max] (the documented range), else null.
pub fn inRange(comptime T: type, text: []const u8, min: T, max: T) ?T {
    const n = std.fmt.parseInt(T, text, 10) catch return null;
    return if (n >= min and n <= max) n else null;
}

/// Commands whose own arguments, flags included, pass through unparsed once
/// the command word is seen (`graff mcp add x -- cmd --flag`,
/// `graff worktree remove <name> --discard`).
const passthrough = [_][]const u8{ "mcp", "computer", "learn", "bot", "keys", "harness-tree", "worktree", "benchmark" };

pub fn passesThrough(command: []const u8) bool {
    for (passthrough) |c| if (std.mem.eql(u8, c, command)) return true;
    return false;
}

/// True when `f` belongs to commands and `command` (positionals[0], null
/// when there is none) is not one of them: `graff --check` without `update`
/// would otherwise start a session, and `--port` without `serve` would do
/// nothing.
pub fn misplaced(f: Flag, command: ?[]const u8) bool {
    if (f.owners.len == 0) return false;
    const word = command orelse return true;
    for (f.owners) |o| if (std.mem.eql(u8, o, word)) return false;
    return true;
}

/// `--check only works with graff update or graff lsp`.
pub fn writeMisplaced(w: *std.Io.Writer, f: Flag) !void {
    try w.print("{s} only works with ", .{f.name});
    for (f.owners, 0..) |o, i| try w.print("{s}graff {s}", .{ if (i == 0) "" else " or ", o });
}

test {
    _ = @import("cli_flags_tests.zig");
}
