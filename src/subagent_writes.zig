//! Cooperative worker write claims, not filesystem permissions. Match entire
//! path components and fold ASCII case conservatively on case-insensitive trees.
//! Legacy unscoped workers may exchange findings concurrently. A worktree cannot
//! write back into the caller tree; an opt-in fallback potentially can.
const std = @import("std");
const fleet = @import("fleet.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Paths = []const []const u8;

pub const invalid = "subagent: write_set must list 1–32 literal workspace-relative paths (no absolute paths, '..', backslashes or globs)";

const readOnly = @import("subagent_readonly.zig").decide;

pub const Claim = struct {
    writer: bool = false,
    root: ?[]const u8 = null,
    paths: Paths = &.{},

    pub fn init(root: ?[]const u8, niche: []const u8, isolation: fleet.Isolation, fallback: bool, prompt: []const u8, paths: Paths) Claim {
        return .{
            .writer = (isolation == .shared_cwd or fallback) and !readOnly(niche, isolation, prompt),
            .root = root,
            .paths = paths,
        };
    }

    pub fn conflicts(a: Claim, b: Claim) bool {
        if (!a.writer or !b.writer) return false;
        if (a.root) |left| if (b.root) |right| {
            // Separate retained worktrees and pipeline items are independent.
            if (std.fs.path.isAbsolute(left) and std.fs.path.isAbsolute(right) and !std.ascii.eqlIgnoreCase(left, right)) return false;
        };
        // No scope on either side is the legacy event/handoff protocol:
        // one worker may be waiting on another worker's early finding.
        // Never serialize that pair. A declared scope still excludes an
        // unknown writer, and the native stale-version guard applies to both.
        if (a.paths.len == 0 or b.paths.len == 0) return a.paths.len != b.paths.len;
        for (a.paths) |left| for (b.paths) |right| {
            if (contains(left, right) or contains(right, left)) return true;
        };
        return false;
    }
};

fn contains(parent: []const u8, path: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(path, parent) and (path.len == parent.len or path[parent.len] == '/');
}

/// Arena-owned, including the bytes: detached children outlive tool inputs.
pub fn parse(arena: Allocator, field: ?Value) !Paths {
    const val = field orelse return &.{};
    if (val != .array or val.array.items.len == 0 or val.array.items.len > 32) return error.InvalidWriteSet;
    const paths = try arena.alloc([]const u8, val.array.items.len);
    for (val.array.items, paths) |entry, *path| {
        if (entry != .string) return error.InvalidWriteSet;
        const s = entry.string;
        if (s.len == 0 or s.len > 1024 or s[0] == '/' or std.mem.indexOfAny(u8, s, ":\\*?[]") != null) return error.InvalidWriteSet;
        for (s) |c| if (std.ascii.isControl(c)) return error.InvalidWriteSet;
        const buf = try arena.alloc(u8, s.len);
        var n: usize = 0;
        var parts = std.mem.tokenizeScalar(u8, s, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..") or std.mem.trim(u8, part, " ").len != part.len) return error.InvalidWriteSet;
            if (n != 0) {
                buf[n] = '/';
                n += 1;
            }
            @memcpy(buf[n..][0..part.len], part);
            n += part.len;
        }
        if (n == 0) return error.InvalidWriteSet;
        path.* = buf[0..n];
    }
    return paths;
}

pub fn copy(arena: Allocator, paths: Paths) !Paths {
    const cloned = try arena.alloc([]const u8, paths.len);
    for (cloned, paths) |*dest, path| dest.* = try arena.dupe(u8, path);
    return cloned;
}

/// Only augment a writable brief. In particular the word "write" in this
/// instruction must never flip an informational worker to a writable one.
pub fn brief(arena: Allocator, niche: []const u8, isolation: fleet.Isolation, prompt: []const u8, paths: Paths) ![]const u8 {
    if (paths.len == 0 or readOnly(niche, isolation, prompt)) return prompt;
    const names = try std.json.Stringify.valueAlloc(arena, paths, .{});
    return std.fmt.allocPrint(arena, "{s}\n\n## Declared write set\nOnly write within these workspace-relative paths: {s}. Report other required edits to the parent instead.", .{ prompt, names });
}
