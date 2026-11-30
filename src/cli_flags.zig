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
    .{ .name = "--output-format", .arg = .value },
    .{ .name = "--max-tool-calls", .arg = .value },
    .{ .name = "--compact-at", .arg = .value },
    .{ .name = "--max-run-tool-calls", .arg = .value },
    .{ .name = "--max-model-calls", .arg = .value },
    .{ .name = "--no-model-resends" },
    .{ .name = "--dedupe-tool-calls" },
    .{ .name = "--no-local-tools" },
    .{ .name = "--clock-sleep" },
    .{ .name = "--rlm" },
    .{ .name = "--old", .aliases = &.{"--no-rlm"} },
    .{ .name = "--orchestrator", .arg = .inline_optional },
    .{ .name = "--no-orchestrator" },
    .{ .name = "--unharnessed", .arg = .inline_optional },
    .{ .name = "--no-unharnessed" },
    .{ .name = "--no-autocommit" },
    .{ .name = "--schema" },
    .{ .name = "--refresh" },
    .{ .name = "--help", .aliases = &.{"-h"} },
    .{ .name = "--version", .aliases = &.{"-V"} },
    .{ .name = "--selftest-spinner" },
    .{ .name = "--selftest-markdown" },
    .{ .name = "--print", .aliases = &.{"-p"} },
    .{ .name = "--force" },
    .{ .name = "--check" },
    .{ .name = "--beta" },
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
    .{ .name = "--host", .arg = .value },
    .{ .name = "--port", .arg = .value },
    .{ .name = "--token", .arg = .value },
    .{ .name = "--name", .arg = .value },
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

test {
    _ = @import("cli_flags_tests.zig");
}
