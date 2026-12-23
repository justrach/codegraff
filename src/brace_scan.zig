//! The brace-expansion part of the read-only command gate (ADR 0425).
const std = @import("std");
const policy = @import("harness_policy.zig");

/// Finds text a shell could brace-expand: `{`, then `,` or `..`, then `}`. One
/// such word becomes several, so `{--pre=x,src}` or `{/etc/passwd,a}` hides an
/// option or a path from every check that reads the command's own words. Bash
/// expands more than balanced lists (`{a},b}`), so only the order counts.
/// `{}`, `stash@{1}` and `@{u}..HEAD` never expand and pass.
pub const BraceScan = struct {
    state: enum { none, open, split } = .none,
    prev: u8 = 0,

    /// Feed the next unquoted character; true once the text could expand.
    pub fn feed(self: *BraceScan, ch: u8) bool {
        const prev = self.prev;
        self.prev = ch;
        switch (self.state) {
            .none => if (ch == '{') {
                self.state = .open;
            },
            .open => if (ch == ',' or (ch == '.' and prev == '.')) {
                self.state = .split;
            },
            .split => return ch == '}',
        }
        return false;
    }
};

pub fn mayExpandBraces(cmd: []const u8) bool {
    var braces: BraceScan = .{};
    for (cmd) |ch| if (braces.feed(ch)) return true;
    return false;
}

test "isSimple: a word the shell could brace-expand is never simple" {
    for ([_][]const u8{
        "rg x {--pre=./ev,src}", "cat {/etc/passwd,a}", "ls {1..3}", "ls {a},b}",  "ls {a}{b},c}",
        "ls x{1}y,z}",           "cat {\"}\",b}",       "ls {,}",    "ls {{a},b}",
    }) |cmd| {
        try std.testing.expect(!policy.isSimple(cmd));
        try std.testing.expect(!policy.readOnlyAllowed(cmd) and !policy.readOnlyExternal(cmd));
        try std.testing.expect(!policy.planReadMatch(cmd, &.{"/etc"}));
    }
    for ([_][]const u8{ "git log @{u}..HEAD", "git show stash@{1}", "git diff HEAD@{2}", "ls {}", "ls a,b", "ls a}" }) |cmd|
        try std.testing.expect(policy.readOnlyAllowed(cmd));
}
