//! Bounded native writes attributed to one shared-checkout background worker.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const max_paths = 64;

pub const Path = struct {
    key: []const u8,
    display_start: usize = 0,

    pub fn display(self: Path) []const u8 {
        return self.key[self.display_start..];
    }
};

pub const Changes = struct {
    mutex: Io.Mutex = .init,
    paths: [max_paths]Path = undefined,
    count: usize = 0,

    pub fn note(self: *Changes, gpa: Allocator, io: Io, path: Path) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.count == max_paths or path.key.len > std.fs.max_path_bytes) return;
        for (self.items()) |existing| {
            if (std.mem.eql(u8, existing.key, path.key)) return;
        }
        self.paths[self.count] = .{
            .key = gpa.dupe(u8, path.key) catch return,
            .display_start = path.display_start,
        };
        self.count += 1;
    }

    /// Read only after the worker has settled, when there are no more writes.
    pub fn items(self: *const Changes) []const Path {
        return self.paths[0..self.count];
    }

    pub fn deinit(self: *Changes, gpa: Allocator) void {
        for (self.items()) |path| gpa.free(path.key);
        self.* = .{};
    }
};

/// Called only from native mutation paths, not from path resolution or reads.
pub fn note(ctx: @import("tools.zig").ToolCtx, resolved: []const u8) void {
    const changes = ctx.subagent_changes orelse return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const key = if (Io.Dir.cwd().realPathFile(ctx.io, resolved, &path_buf)) |len| path_buf[0..len] else |_| resolved;
    var start: usize = 0;
    if (ctx.agent_cwd) |cwd| {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const canonical = if (Io.Dir.cwd().realPathFile(ctx.io, cwd, &cwd_buf)) |len| cwd_buf[0..len] else |_| cwd;
        const base = std.mem.trimEnd(u8, canonical, &.{std.fs.path.sep});
        if (key.len > base.len and key[base.len] == std.fs.path.sep and std.mem.startsWith(u8, key, base)) start = base.len + 1;
    }
    changes.note(ctx.gpa, ctx.io, .{ .key = key, .display_start = start });
}
