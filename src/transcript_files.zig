//! The FILES that make up one transcript (#441), named in one place so the
//! writer, the rename, the archive sweep and a future reader agree on them.
//!
//! For an owner `<o>` in directory `<d>` (`.graff/sessions` for a session,
//! `.graff/sessions/<root>.sub` for a subagent):
//!
//!   <d>/<o>.transcript.jsonl        the live generation, appended to
//!   <d>/<o>.transcript.<N>.jsonl    rotated generation N (1 = oldest), never rewritten
//!   <d>/<o>.transcript[.<N>].idx.jsonl   the sidecar index of each one
//!   <d>/<o>.sub/                    a session's subagent transcripts
//!
//! A generation number is never reused: rotation takes the next number above
//! every one on disk, and every move here refuses a taken target, so no step
//! of the lifecycle can overwrite a line that was already written.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const stem = ".transcript";
pub const ext = ".jsonl";
pub const idx_tag = ".idx";
pub const sub_suffix = ".sub";

/// A parsed transcript filename. `gen` null is the live generation.
pub const Name = struct { owner: []const u8, gen: ?u32 = null, idx: bool = false };

/// `<owner>.transcript[.N][.idx].jsonl` -> its parts; null for any other name.
/// Parsed from the END, so an owner that itself contains ".transcript." still
/// parses to the whole owner.
pub fn parse(file: []const u8) ?Name {
    if (!std.mem.endsWith(u8, file, ext)) return null;
    var rest = file[0 .. file.len - ext.len];
    var out: Name = .{ .owner = "" };
    if (std.mem.endsWith(u8, rest, idx_tag)) {
        out.idx = true;
        rest = rest[0 .. rest.len - idx_tag.len];
    }
    if (std.mem.lastIndexOfScalar(u8, rest, '.')) |dot| {
        const tail = rest[dot + 1 ..];
        if (tail.len > 0 and tail.len <= 9 and allDigits(tail)) {
            const n = std.fmt.parseInt(u32, tail, 10) catch return null;
            if (n == 0) return null;
            out.gen = n;
            rest = rest[0..dot];
        }
    }
    if (!std.mem.endsWith(u8, rest, stem)) return null;
    out.owner = rest[0 .. rest.len - stem.len];
    return if (out.owner.len == 0) null else out;
}

fn allDigits(s: []const u8) bool {
    for (s) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// The basename for `name`. Inverse of `parse`.
pub fn basename(arena: Allocator, name: Name) ![]const u8 {
    var gen_buf: [12]u8 = undefined;
    const gen = if (name.gen) |n| try std.fmt.bufPrint(&gen_buf, ".{d}", .{n}) else "";
    return std.fmt.allocPrint(arena, "{s}{s}{s}{s}{s}", .{ name.owner, stem, gen, if (name.idx) idx_tag else "", ext });
}

/// `<dir>/<basename>`, forward-slashed (session_index.zig's invariant).
pub fn path(arena: Allocator, dir: []const u8, name: Name) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, try basename(arena, name) });
}

/// The rotated generation numbers of `owner` in `dir`, ascending. Read from
/// the directory rather than probed one by one, so a gap (a generation someone
/// deleted by hand) never hides the ones after it.
pub fn generations(io: Io, base: Io.Dir, arena: Allocator, dir: []const u8, owner: []const u8) []u32 {
    var out: std.ArrayList(u32) = .empty;
    var d = base.openDir(io, dir, .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const n = parse(entry.name) orelse continue;
        if (n.idx or n.gen == null or !std.mem.eql(u8, n.owner, owner)) continue;
        out.append(arena, n.gen.?) catch break;
    }
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.items;
}

/// True when `entry` belongs to `owner`'s transcript group: one of its
/// transcript or index files, or its subagent directory.
pub fn inGroup(entry: []const u8, is_dir: bool, owner: []const u8) bool {
    if (is_dir) return entry.len == owner.len + sub_suffix.len and
        std.mem.startsWith(u8, entry, owner) and std.mem.endsWith(u8, entry, sub_suffix);
    const n = parse(entry) orelse return false;
    return std.mem.eql(u8, n.owner, owner);
}

/// Every entry of `owner`'s group in `dir`, by basename.
pub fn group(io: Io, base: Io.Dir, arena: Allocator, dir: []const u8, owner: []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var d = base.openDir(io, dir, .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (!inGroup(entry.name, entry.kind == .directory, owner)) continue;
        out.append(arena, arena.dupe(u8, entry.name) catch continue) catch break;
    }
    return out.items;
}

/// The name `member` takes when its group moves from `from` to `to`: the owner
/// prefix swapped, the generation/index/`.sub` suffix kept.
pub fn retarget(arena: Allocator, member: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    std.debug.assert(std.mem.startsWith(u8, member, from));
    return std.fmt.allocPrint(arena, "{s}{s}", .{ to, member[from.len..] });
}

/// True when none of `members`, renamed from `from` to `to`, exists in `dir`.
pub fn targetsFree(io: Io, base: Io.Dir, arena: Allocator, dir: []const u8, members: []const []const u8, from: []const u8, to: []const u8) bool {
    for (members) |m| {
        const target = retarget(arena, m, from, to) catch return false;
        const p = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, target }) catch return false;
        if (base.statFile(io, p, .{})) |_| return false else |err| if (err != error.FileNotFound) return false;
    }
    return true;
}

pub const MoveError = error{ PathAlreadyExists, MoveFailed };

/// Move `members` (basenames in `from_dir`, all owned by `from`) to `to_dir`
/// under owner `to`. Never replaces anything: a taken target fails the whole
/// move before any file is touched, and a failure part-way moves back what
/// already went, so a group is never split by a move that did not finish.
pub fn moveMembers(io: Io, base: Io.Dir, arena: Allocator, from_dir: []const u8, members: []const []const u8, from: []const u8, to_dir: []const u8, to: []const u8) MoveError!void {
    if (members.len == 0) return;
    if (!targetsFree(io, base, arena, to_dir, members, from, to)) return error.PathAlreadyExists;
    base.createDirPath(io, to_dir) catch return error.MoveFailed;
    for (members, 0..) |m, i| {
        const src = std.fmt.allocPrint(arena, "{s}/{s}", .{ from_dir, m }) catch return error.MoveFailed;
        const dst = std.fmt.allocPrint(arena, "{s}/{s}", .{ to_dir, retarget(arena, m, from, to) catch return error.MoveFailed }) catch return error.MoveFailed;
        movePreserve(io, base, src, dst) catch {
            for (members[0..i]) |back| {
                const s = std.fmt.allocPrint(arena, "{s}/{s}", .{ from_dir, back }) catch continue;
                const d = std.fmt.allocPrint(arena, "{s}/{s}", .{ to_dir, retarget(arena, back, from, to) catch continue }) catch continue;
                movePreserve(io, base, d, s) catch {};
            }
            return error.MoveFailed;
        };
    }
}

/// `owner`'s whole group, `from_dir` -> `to_dir` as `to`. A group with nothing
/// on disk is a successful no-op.
pub fn moveGroup(io: Io, base: Io.Dir, arena: Allocator, from_dir: []const u8, from: []const u8, to_dir: []const u8, to: []const u8) MoveError!void {
    return moveMembers(io, base, arena, from_dir, group(io, base, arena, from_dir, from), from, to_dir, to);
}

/// A rename that refuses a taken target. Falls back to check-then-rename only
/// where the filesystem has no atomic non-replacing rename at all.
pub fn movePreserve(io: Io, base: Io.Dir, src: []const u8, dst: []const u8) !void {
    base.renamePreserve(src, base, dst, io) catch |err| switch (err) {
        error.OperationUnsupported => {
            if (base.statFile(io, dst, .{})) |_| return error.PathAlreadyExists else |e| if (e != error.FileNotFound) return e;
            try base.rename(src, base, dst, io);
        },
        else => return err,
    };
}
