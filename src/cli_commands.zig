//! The top-level command words and the argv triage that decides whether the
//! positionals are a command, a one-shot prompt, or a mistyped command
//! (ADR 0364). `route` is pure so the whole rule is one table of tests.
//!
//! A single bare command-shaped word that is not a graff command is refused
//! without -p when it is a conventional CLI verb graff does not implement
//! (`reserved`) or a near miss of a real command. Anything else, every
//! multi-word prompt, and everything after -p/--print stays a prompt.
const std = @import("std");
const build_options = @import("build_options");

pub const Kind = enum {
    /// Never a one-shot prompt (args.parse's `is_subcommand`).
    subcommand,
    /// A subcommand without -p; `graff -p <word>` is a prompt.
    subcommand_unless_print,
    /// Dispatched on positionals[0] before any prompt runs, but never part
    /// of `is_subcommand`, so the joined positionals still form a prompt.
    dispatched,
};

pub const Command = struct {
    name: []const u8,
    kind: Kind,
    /// False when this build compiles the command out (-Dminimal etc.).
    available: bool = true,
};

const extras = build_options.extras;
const serve = build_options.serve;

/// Every word graff dispatches on positionals[0], on any front end that reads
/// argv: args.parse, startup.runSubcommand, lsp_cli, session_run (repl),
/// acp, session_start (title), external_tui (tui).
pub const commands = [_]Command{
    .{ .name = "login", .kind = .subcommand },
    .{ .name = "logout", .kind = .subcommand },
    .{ .name = "key", .kind = .subcommand },
    .{ .name = "mcp", .kind = .subcommand },
    .{ .name = "computer", .kind = .subcommand },
    .{ .name = "learn", .kind = .subcommand },
    .{ .name = "serve", .kind = .subcommand },
    .{ .name = "update", .kind = .subcommand },
    .{ .name = "title", .kind = .subcommand },
    .{ .name = "repl", .kind = .subcommand },
    .{ .name = "tui", .kind = .subcommand_unless_print },
    .{ .name = "changelog", .kind = .subcommand_unless_print },
    .{ .name = "benchmark", .kind = .subcommand_unless_print, .available = !build_options.minimal },
    .{ .name = "worktree", .kind = .subcommand },
    .{ .name = "harness-tree", .kind = .subcommand },
    .{ .name = "extensions", .kind = .subcommand },
    .{ .name = "lsp", .kind = .subcommand },
    .{ .name = "sandboxes", .kind = .subcommand },
    .{ .name = "cube", .kind = .subcommand },
    .{ .name = "models", .kind = .subcommand },
    .{ .name = "remote-control", .kind = .subcommand },
    .{ .name = "remote", .kind = .subcommand },
    .{ .name = "acp", .kind = .subcommand },
    .{ .name = "plugins", .kind = .dispatched, .available = extras },
    .{ .name = "servers", .kind = .dispatched, .available = extras },
    .{ .name = "doctor", .kind = .dispatched, .available = extras },
    .{ .name = "peer", .kind = .dispatched, .available = extras },
    .{ .name = "bot", .kind = .dispatched, .available = extras },
    .{ .name = "keys", .kind = .dispatched, .available = extras },
    .{ .name = "refresh", .kind = .dispatched },
    .{ .name = "route", .kind = .dispatched },
};

/// Conventional CLI verbs graff does not implement, each with the graff
/// spelling that does the job when there is one. Words that read as a
/// coding request (test, build, fix, run, debug, check, review, list, ls)
/// are left out on purpose: as one-word prompts they keep working.
pub const reserved = [_]struct { word: []const u8, hint: ?[]const u8 = null }{
    .{ .word = "status" },
    .{ .word = "version", .hint = "graff --version" },
    .{ .word = "help", .hint = "graff --help" },
    .{ .word = "usage", .hint = "graff --help" },
    .{ .word = "config" },
    .{ .word = "configure" },
    .{ .word = "settings" },
    .{ .word = "init" },
    .{ .word = "setup" },
    .{ .word = "info" },
    .{ .word = "env" },
    .{ .word = "upgrade", .hint = "graff update" },
    .{ .word = "uninstall" },
    .{ .word = "auth", .hint = "graff login" },
    .{ .word = "signin", .hint = "graff login" },
    .{ .word = "signout", .hint = "graff logout" },
    .{ .word = "whoami" },
    .{ .word = "sessions", .hint = "graff --continue or graff --resume <name>" },
    .{ .word = "completion" },
    .{ .word = "completions" },
    .{ .word = "whatsnew", .hint = "graff changelog" },
    .{ .word = "whats-new", .hint = "graff changelog" },
};

pub fn find(word: []const u8) ?Command {
    for (commands) |c| if (std.mem.eql(u8, c.name, word)) return c;
    return null;
}

/// True when positionals[0] is never a one-shot prompt (args.parse's
/// `is_subcommand`; the acp side effect stays with acp.isAcpSubcommand).
pub fn isSubcommand(word: []const u8, print: bool) bool {
    const c = find(word) orelse return false;
    return switch (c.kind) {
        .subcommand => true,
        .subcommand_unless_print => !print,
        .dispatched => false,
    };
}

pub const Unknown = struct {
    word: []const u8,
    /// A graff invocation to try instead, e.g. "graff update".
    suggestion: ?[]const u8 = null,
};

pub const Route = union(enum) {
    /// No positionals: the REPL (or the --json loop).
    interactive,
    command: []const u8,
    prompt,
    /// A usage error: no model call, no session.
    unknown: Unknown,
};

pub fn route(positionals: []const []const u8, print: bool) Route {
    if (positionals.len == 0) return .interactive;
    const word = positionals[0];
    if (find(word)) |c| {
        // A compiled-out subcommand is still never a prompt (is_subcommand).
        if (c.kind == .subcommand) return .{ .command = c.name };
        if (c.available and (c.kind == .dispatched or !print)) return .{ .command = c.name };
    }
    if (print or positionals.len != 1 or !commandShaped(word)) return .prompt;
    if (find(word)) |c| if (!c.available) return .{ .unknown = .{ .word = word } };
    for (reserved) |r| if (std.mem.eql(u8, r.word, word))
        return .{ .unknown = .{ .word = word, .suggestion = r.hint orelse nearMiss(word) } };
    if (nearMiss(word)) |name| return .{ .unknown = .{ .word = word, .suggestion = name } };
    return .prompt;
}

/// Lowercase letters, digits and hyphens, starting with a letter: what a
/// command name looks like. Anything with a space, capital, dot, slash or
/// punctuation is prose or a path, and stays a prompt.
pub fn commandShaped(word: []const u8) bool {
    if (word.len < 2 or word.len > 32 or !std.ascii.isLower(word[0])) return false;
    for (word) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-')) return false;
    return true;
}

/// The real command `word` is a near miss of: optimal-string-alignment
/// distance 1 for 5-7 letter names, 2 for 8+. Names under 5 letters (key,
/// mcp, tui, repl, peer, cube, keys…) sit one edit from ordinary words, so
/// they are never suggested. Returns "graff <name>".
pub fn nearMiss(word: []const u8) ?[]const u8 {
    if (word.len < 4) return null;
    var best: ?[]const u8 = null;
    var best_d: usize = std.math.maxInt(usize);
    inline for (commands) |c| {
        if (c.available and c.name.len >= 5) {
            const limit: usize = if (c.name.len >= 8) 2 else 1;
            const d = distance(word, c.name, limit);
            if (d <= limit and d < best_d) {
                best_d = d;
                best = "graff " ++ c.name;
            }
        }
    }
    return best;
}

/// Optimal string alignment distance (adjacent transpositions count 1);
/// limit + 1 when the lengths alone already differ by more than `limit`.
fn distance(a: []const u8, b: []const u8, limit: usize) usize {
    const max = 33;
    if (a.len >= max or b.len >= max) return limit + 1;
    if ((if (a.len > b.len) a.len - b.len else b.len - a.len) > limit) return limit + 1;
    var rows: [3][max]usize = undefined;
    for (0..b.len + 1) |j| rows[1][j] = j;
    for (1..a.len + 1) |i| {
        const cur = &rows[(i + 1) % 3];
        const prev = &rows[i % 3];
        const prev2 = &rows[(i + 2) % 3];
        cur[0] = i;
        for (1..b.len + 1) |j| {
            const cost: usize = if (a[i - 1] == b[j - 1]) 0 else 1;
            var d = @min(@min(prev[j] + 1, cur[j - 1] + 1), prev[j - 1] + cost);
            if (i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]) d = @min(d, prev2[j - 2] + 1);
            cur[j] = d;
        }
    }
    return rows[(a.len + 1) % 3][b.len];
}

/// The usage line for a command invoked without an operand it cannot do
/// without, checked in args.parse before any credential or network work;
/// null when the positionals are well formed (ADR 0374).
pub fn usageError(positionals: []const []const u8) ?[]const u8 {
    if (positionals.len == 1 and std.mem.eql(u8, positionals[0], "title")) return "usage: graff title <prompt>";
    return null;
}

/// The usage error for `route`'s `.unknown`, on stderr. Exit status 1 like
/// every other graff usage error (std.process.fatal: unknown flag, missing
/// flag value, unknown login).
pub fn refuse(u: Unknown) noreturn {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    writeRefusal(&w, u) catch {};
    std.debug.print("{s}", .{w.buffered()});
    std.process.exit(1);
}

pub fn writeRefusal(w: *std.Io.Writer, u: Unknown) !void {
    try w.print("graff: unknown command '{s}'\n", .{u.word});
    if (u.suggestion) |s| try w.print("  did you mean: {s}\n", .{s});
    try w.print("  to send it as a prompt: graff -p \"{s}\"\n", .{u.word});
    try w.writeAll("  graff --help lists the commands\n");
}

test {
    _ = @import("cli_commands_tests.zig");
}
