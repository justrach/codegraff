//! Table tests for cli_commands.route (ADR 0364): argv → command, prompt,
//! or usage error. `positionals` is what args.parse collects from `argv`
//! (flags such as --json and -p are consumed by the parser; `print` is -p).
const std = @import("std");
const cmds = @import("cli_commands.zig");

const Want = union(enum) { interactive, command: []const u8, prompt, unknown: ?[]const u8 };

const Case = struct { argv: []const u8, positionals: []const []const u8, print: bool = false, want: Want };

const cases = [_]Case{
    // The regressions: a mistyped or conventional verb is not a paid prompt.
    .{ .argv = "status --json", .positionals = &.{"status"}, .want = .{ .unknown = null } },
    .{ .argv = "status", .positionals = &.{"status"}, .want = .{ .unknown = null } },
    .{ .argv = "upgrade", .positionals = &.{"upgrade"}, .want = .{ .unknown = "graff update" } },
    .{ .argv = "version", .positionals = &.{"version"}, .want = .{ .unknown = "graff --version" } },
    .{ .argv = "help", .positionals = &.{"help"}, .want = .{ .unknown = "graff --help" } },
    .{ .argv = "init", .positionals = &.{"init"}, .want = .{ .unknown = null } },
    .{ .argv = "config", .positionals = &.{"config"}, .want = .{ .unknown = null } },
    .{ .argv = "whatsnew", .positionals = &.{"whatsnew"}, .want = .{ .unknown = "graff changelog" } },
    // Near misses of real commands.
    .{ .argv = "updte", .positionals = &.{"updte"}, .want = .{ .unknown = "graff update" } },
    .{ .argv = "model", .positionals = &.{"model"}, .want = .{ .unknown = "graff models" } },
    .{ .argv = "doctr --json", .positionals = &.{"doctr"}, .want = .{ .unknown = "graff doctor" } },
    .{ .argv = "logni", .positionals = &.{"logni"}, .want = .{ .unknown = "graff login" } },
    .{ .argv = "worktrees", .positionals = &.{"worktrees"}, .want = .{ .unknown = "graff worktree" } },
    .{ .argv = "sandbox", .positionals = &.{"sandbox"}, .want = .{ .unknown = "graff sandboxes" } },
    .{ .argv = "chnagelog", .positionals = &.{"chnagelog"}, .want = .{ .unknown = "graff changelog" } },
    // Real commands are commands.
    .{ .argv = "doctor", .positionals = &.{"doctor"}, .want = .{ .command = "doctor" } },
    .{ .argv = "doctor --json", .positionals = &.{"doctor"}, .want = .{ .command = "doctor" } },
    .{ .argv = "logout chatgpt", .positionals = &.{ "logout", "chatgpt" }, .want = .{ .command = "logout" } },
    .{ .argv = "changelog", .positionals = &.{"changelog"}, .want = .{ .command = "changelog" } },
    .{ .argv = "benchmark --json", .positionals = &.{ "benchmark", "--json" }, .want = .{ .command = "benchmark" } },
    .{ .argv = "-p benchmark", .positionals = &.{"benchmark"}, .print = true, .want = .prompt },
    // -p always means a prompt, even a one-word one.
    .{ .argv = "-p status", .positionals = &.{"status"}, .print = true, .want = .prompt },
    .{ .argv = "-p updte", .positionals = &.{"updte"}, .print = true, .want = .prompt },
    .{ .argv = "-p changelog", .positionals = &.{"changelog"}, .print = true, .want = .prompt },
    .{ .argv = "--print help", .positionals = &.{"help"}, .print = true, .want = .prompt },
    .{ .argv = "-p tui", .positionals = &.{"tui"}, .print = true, .want = .prompt },
    // Prompts stay prompts.
    .{ .argv = "\"fix the failing test\"", .positionals = &.{"fix the failing test"}, .want = .prompt },
    .{ .argv = "fix the failing test", .positionals = &.{ "fix", "the", "failing", "test" }, .want = .prompt },
    .{ .argv = "status of the build", .positionals = &.{ "status", "of", "the", "build" }, .want = .prompt },
    .{ .argv = "-p \"fix the failing test\"", .positionals = &.{"fix the failing test"}, .print = true, .want = .prompt },
    .{ .argv = "hi", .positionals = &.{"hi"}, .want = .prompt },
    .{ .argv = "continue", .positionals = &.{"continue"}, .want = .prompt },
    .{ .argv = "test", .positionals = &.{"test"}, .want = .prompt },
    .{ .argv = "build", .positionals = &.{"build"}, .want = .prompt },
    .{ .argv = "review", .positionals = &.{"review"}, .want = .prompt },
    .{ .argv = "Status", .positionals = &.{"Status"}, .want = .prompt },
    .{ .argv = "status?", .positionals = &.{"status?"}, .want = .prompt },
    .{ .argv = "README.md", .positionals = &.{"README.md"}, .want = .prompt },
    .{ .argv = "pee", .positionals = &.{"pee"}, .want = .prompt },
    .{ .argv = "real", .positionals = &.{"real"}, .want = .prompt },
    .{ .argv = "(none)", .positionals = &.{}, .want = .interactive },
};

fn expectRoute(case: Case) !void {
    const got = cmds.route(case.positionals, case.print);
    errdefer std.debug.print("argv `{s}`: got {any}\n", .{ case.argv, got });
    switch (case.want) {
        .interactive => try std.testing.expect(got == .interactive),
        .prompt => try std.testing.expect(got == .prompt),
        .command => |name| {
            try std.testing.expect(got == .command);
            try std.testing.expectEqualStrings(name, got.command);
        },
        .unknown => |suggestion| {
            try std.testing.expect(got == .unknown);
            try std.testing.expectEqualStrings(case.positionals[0], got.unknown.word);
            if (suggestion) |s| try std.testing.expectEqualStrings(s, got.unknown.suggestion orelse "(none)") else try std.testing.expect(got.unknown.suggestion == null);
        },
    }
}

test "route: argv table of commands, prompts, and unknown commands (ADR 0364)" {
    for (cases) |case| try expectRoute(case);
}

test "route: every real command routes to itself, so nothing reserved can shadow one" {
    for (cmds.commands) |c| {
        const got = cmds.route(&.{c.name}, false);
        if (!c.available and c.kind != .subcommand) {
            try std.testing.expect(got == .unknown);
            continue;
        }
        errdefer std.debug.print("command `{s}`: got {any}\n", .{ c.name, got });
        try std.testing.expect(got == .command);
        try std.testing.expectEqualStrings(c.name, got.command);
        // With arguments too (`graff doctor --json`, `graff logout chatgpt`).
        try std.testing.expect(cmds.route(&.{ c.name, "x" }, false) == .command);
        for (cmds.reserved) |r| try std.testing.expect(!std.mem.eql(u8, r.word, c.name));
    }
}

test "route: every reserved word is refused without -p and a prompt with it" {
    for (cmds.reserved) |r| {
        try std.testing.expect(cmds.route(&.{r.word}, false) == .unknown);
        try std.testing.expect(cmds.route(&.{r.word}, true) == .prompt);
        try std.testing.expect(cmds.route(&.{ r.word, "please" }, false) == .prompt);
    }
}

test "isSubcommand keeps the pre-0364 is_subcommand set" {
    const was = [_][]const u8{ "login", "computer", "logout", "key", "mcp", "learn", "climb", "serve", "update", "title", "repl", "worktree", "harness-tree", "extensions", "lsp", "sandboxes", "cube", "models", "remote-control", "remote", "acp" };
    for (was) |w| {
        try std.testing.expect(cmds.isSubcommand(w, false));
        try std.testing.expect(cmds.isSubcommand(w, true));
    }
    try std.testing.expect(cmds.isSubcommand("tui", false));
    try std.testing.expect(!cmds.isSubcommand("tui", true));
    for ([_][]const u8{ "plugins", "servers", "doctor", "bot", "keys", "refresh", "route", "status", "hi" }) |w|
        try std.testing.expect(!cmds.isSubcommand(w, false));
}

test "the refusal names the -p escape hatch and the suggestion" {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try cmds.writeRefusal(&w, .{ .word = "updte", .suggestion = "graff update" });
    try std.testing.expectEqualStrings(
        \\graff: unknown command 'updte'
        \\  did you mean: graff update
        \\  to send it as a prompt: graff -p "updte"
        \\  graff --help lists the commands
        \\
    , w.buffered());
}

test "commandShaped and nearMiss stay conservative" {
    try std.testing.expect(cmds.commandShaped("remote-control"));
    try std.testing.expect(!cmds.commandShaped("a"));
    try std.testing.expect(!cmds.commandShaped("-p"));
    try std.testing.expect(!cmds.commandShaped("fix it"));
    try std.testing.expect(!cmds.commandShaped("Doctor"));
    try std.testing.expect(cmds.nearMiss("hello") == null);
    try std.testing.expect(cmds.nearMiss("lean") != null); // `graff lean` is a dropped `--lean`
    try std.testing.expect(cmds.nearMiss("peek") == null); // 4-letter names are never suggested
    try std.testing.expect(cmds.nearMiss("cute") == null);
    try std.testing.expect(cmds.nearMiss("reply") == null);
}

/// True when `text` contains `word` as a whole token: the next byte is not a
/// letter, digit or hyphen (`graff remote` must not match `graff remote-control`).
pub fn mentions(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| {
        const end = at + word.len;
        if (end == text.len or !(std.ascii.isAlphanumeric(text[end]) or text[end] == '-')) return true;
        from = at + 1;
    }
    return false;
}

test "--help names every command graff dispatches (ADR 0374)" {
    const build_options = @import("build_options");
    const usage = @import("cli_text_source.zig").usage_text;
    inline for (cmds.commands) |c| {
        // `graff learn` is compiled out of minimal builds, and its help line with it.
        const shown = !std.mem.eql(u8, c.name, "learn") or build_options.learn or !build_options.minimal;
        if (shown) {
            errdefer std.debug.print("`graff {s}` is missing from usage_text\n", .{c.name});
            try std.testing.expect(mentions(usage, "graff " ++ c.name));
        }
    }
    try std.testing.expect(!mentions("graff remote-control", "graff remote"));
}

test "usageError: graff title without a prompt is refused before credentials" {
    try std.testing.expectEqualStrings("usage: graff title <prompt>", cmds.usageError(&.{"title"}).?);
    try std.testing.expect(cmds.usageError(&.{ "title", "fix the build" }) == null);
    try std.testing.expect(cmds.usageError(&.{}) == null);
    try std.testing.expect(cmds.usageError(&.{"fix the title"}) == null);
}
