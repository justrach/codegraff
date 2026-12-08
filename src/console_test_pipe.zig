//! Pipes and a reader thread for the console tests (ADR 0388).

const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const io = std.testing.io;
const gpa = std.testing.allocator;

pub const Pipe = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,

    pub fn open() !Pipe {
        const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn file(p: Pipe) Io.File {
        return .{ .handle = p.write_fd, .flags = .{ .nonblocking = false } };
    }

    pub fn closeWrite(p: *Pipe) void {
        if (p.write_fd < 0) return;
        _ = posix.system.close(p.write_fd);
        p.write_fd = -1;
    }

    pub fn closeRead(p: *Pipe) void {
        if (p.read_fd < 0) return;
        _ = posix.system.close(p.read_fd);
        p.read_fd = -1;
    }

    /// Fills the pipe until a write would block, so the next blocking write
    /// to it waits until someone reads. Returns how many bytes it took.
    pub fn fill(p: Pipe) !usize {
        const fl = posix.system.fcntl(p.write_fd, posix.F.GETFL, @as(usize, 0));
        if (posix.errno(fl) != .SUCCESS) return error.Fcntl;
        const nonblock: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
        if (posix.errno(posix.system.fcntl(p.write_fd, posix.F.SETFL, @as(usize, @intCast(fl)) | nonblock)) != .SUCCESS) return error.Fcntl;
        defer _ = posix.system.fcntl(p.write_fd, posix.F.SETFL, @as(usize, @intCast(fl)));
        const block: [4096]u8 = @splat('#');
        var total: usize = 0;
        while (true) {
            const rc = posix.system.write(p.write_fd, &block, block.len);
            switch (posix.errno(rc)) {
                .SUCCESS => total += @intCast(rc),
                .AGAIN => return total,
                .INTR => continue,
                else => return error.Write,
            }
        }
    }
};

/// Reads a pipe to EOF on its own thread.
pub const Collector = struct {
    fd: posix.fd_t,
    bytes: std.ArrayList(u8) = .empty,
    thread: ?std.Thread = null,

    pub fn start(self: *Collector) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Collector) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const rc = posix.system.read(self.fd, &buf, buf.len);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    if (n == 0) return;
                    self.bytes.appendSlice(gpa, buf[0..n]) catch return;
                },
                .INTR => continue,
                else => return,
            }
        }
    }

    pub fn join(self: *Collector) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    /// Closes the write end, waits for EOF and frees: safe on any exit path.
    pub fn finish(self: *Collector, pipe: *Pipe) void {
        pipe.closeWrite();
        self.join();
        self.deinit();
    }

    pub fn deinit(self: *Collector) void {
        self.bytes.deinit(gpa);
    }
};

pub fn nowMs() i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

pub fn sleepMs(ms: u64) void {
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}
