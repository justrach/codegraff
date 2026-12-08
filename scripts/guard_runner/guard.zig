//! A page-per-allocation allocator for finding memory errors made through
//! raw pointers.
//!
//! Every allocation gets its own pages with an inaccessible guard page on
//! each side, and is placed so that it ends right at the trailing guard.
//! Freed pages are made inaccessible and held in quarantine instead of being
//! reused, so:
//!
//! * reading or writing past the end faults immediately,
//! * any access after free faults immediately,
//! * a second free is reported,
//! * a resize always moves, so pointers held across it fault.
//!
//! With `installFaultHandler`, a fault on one of these pages is explained
//! before the usual crash output: use after free, overrun or underrun, the
//! allocation it belongs to and, in Debug builds, where it was freed.
//!
//! The cost is at least three pages of address space per allocation and a
//! system call or three per alloc and free. Use it for tests and debugging,
//! not production.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const posix = std.posix;

comptime {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding)
        @compileError("GuardAllocator needs mmap and mprotect, which Windows, WASI and freestanding targets lack");
}

pub const GuardAllocator = struct {
    quarantine_capacity: usize,
    /// Freed allocations, oldest at `head`. Mapped from the OS on the first
    /// allocation, never from a user allocator.
    quarantine: []Freed = &.{},
    head: usize = 0,
    count: usize = 0,
    /// Live allocations, so that `free` can tell a double free from a valid
    /// one in constant time and the fault reporter can name the allocation
    /// that owns a guard page.
    ///
    /// An open-addressing table keyed by start address, with linear probing,
    /// kept at most half full. It lives in its own mapping and doubles when
    /// it fills. An entry is 16 bytes next to the three or more pages the
    /// allocation itself costs, and insert and remove are O(1). A fault
    /// scans the whole table, which is fine because it happens once.
    live: []Live = &.{},
    live_count: usize = 0,
    lock: std.atomic.Value(bool) = .init(false),

    /// Any number of threads may use one `GuardAllocator` at once.
    pub const checked_sync = true;

    pub const Options = struct {
        /// How many freed allocations stay inaccessible before the oldest is
        /// returned to the OS. After that its addresses can be reused and a
        /// stale access to it may go undetected. Zero returns freed memory
        /// to the OS at once.
        quarantine: usize = 8192,
    };

    pub const init: GuardAllocator = .initOptions(.{});

    pub fn initOptions(options: Options) GuardAllocator {
        return .{ .quarantine_capacity = options.quarantine };
    }

    /// Frames of the freeing call stack kept for each quarantined
    /// allocation, printed by the fault reporter. Debug builds only.
    pub const free_trace_frames = if (builtin.mode == .debug and std.debug.sys_can_stack_trace) 6 else 0;

    const Live = struct {
        /// Zero marks an empty slot.
        start: usize,
        len: usize,
    };

    const Freed = struct {
        start: usize,
        len: usize,
        trace_len: usize,
        trace: [free_trace_frames]usize,
    };

    /// The pages behind one allocation.
    const Span = struct {
        /// Start of the leading guard page.
        base: usize,
        /// Start of the first data page.
        data: usize,
        /// Start of the trailing guard page.
        end: usize,

        fn of(start: usize, len: usize) Span {
            const page = std.heap.pageSize();
            const data = std.mem.alignBackward(usize, start, page);
            return .{
                .base = data - page,
                .data = data,
                .end = std.mem.alignForward(usize, start + @max(len, 1), page),
            };
        }

        fn total(s: Span) usize {
            return s.end + std.heap.pageSize() - s.base;
        }
    };

    /// Returns quarantined pages and bookkeeping to the OS, and restores the
    /// previous fault handlers if this allocator installed its own. Returns
    /// the number of allocations never freed; their pages stay mapped.
    pub fn deinit(self: *GuardAllocator) usize {
        if (fault_reporter.watched.load(.acquire) == self) uninstallFaultHandler();
        for (0..self.count) |i| {
            const freed = self.quarantine[(self.head + i) % self.quarantine_capacity];
            unmapSpan(.of(freed.start, freed.len));
        }
        unmapTable(Freed, self.quarantine);
        unmapTable(Live, self.live);
        const leaked = self.live_count;
        self.* = undefined;
        return leaked;
    }

    pub fn allocator(self: *GuardAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn acquire(self: *GuardAllocator) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn tryAcquire(self: *GuardAllocator, attempts: usize) bool {
        for (0..attempts) |_| {
            if (!self.lock.swap(true, .acquire)) return true;
            std.atomic.spinLoopHint();
        }
        return false;
    }

    fn unlock(self: *GuardAllocator) void {
        self.lock.store(false, .release);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const self: *GuardAllocator = @ptrCast(@alignCast(ctx));
        const page = std.heap.pageSize();
        const alignment_bytes = alignment.toByteUnits();
        if (alignment_bytes > page) return null;
        const n = @max(len, 1);
        const data_len = std.mem.alignForward(usize, n, page);
        const map = posix.mmap(
            null,
            data_len + 2 * page,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return null;
        const base = @intFromPtr(map.ptr);
        protect(base, page);
        protect(base + page + data_len, page);
        // Push the allocation up against the trailing guard page.
        const start = base + page + std.mem.alignBackward(usize, data_len - n, alignment_bytes);

        self.acquire();
        defer self.unlock();
        if (!self.reserve()) {
            posix.munmap(map);
            return null;
        }
        self.livePlace(.{ .start = start, .len = len });
        self.live_count += 1;
        return @ptrFromInt(start);
    }

    fn resize(_: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        // Moving on every size change is the point: it turns pointers held
        // across a reallocation into faults.
        return new_len == memory.len;
    }

    fn remap(_: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) ?[*]u8 {
        return if (new_len == memory.len) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, _: Alignment, ra: usize) void {
        const self: *GuardAllocator = @ptrCast(@alignCast(ctx));
        const start = @intFromPtr(memory.ptr);
        var freed: Freed = .{ .start = start, .len = undefined, .trace_len = 0, .trace = undefined };
        if (free_trace_frames != 0) {
            const first = if (ra != 0) ra else @returnAddress();
            freed.trace_len = std.debug.captureCurrentStackTrace(.{ .first_address = first }, &freed.trace).return_addresses.len;
        }

        self.acquire();
        const index = self.liveFind(start) orelse {
            const double = self.quarantineFind(start) != null;
            self.unlock();
            if (double) @panic("guard: double free detected by GuardAllocator");
            @panic("guard: free of memory that is not a live GuardAllocator allocation");
        };
        // The recorded length, not the caller's, decides which pages go.
        freed.len = self.live[index].len;
        self.liveRemove(index);
        self.unlock();

        const span: Span = .of(start, freed.len);
        if (self.quarantine_capacity == 0) return unmapSpan(span);
        // Protect before publishing, so that an eviction by another thread
        // never unmaps pages this thread is still changing.
        protect(span.base, span.total());

        self.acquire();
        var evicted: ?Freed = null;
        if (self.count == self.quarantine_capacity) {
            evicted = self.quarantine[self.head];
            self.head = (self.head + 1) % self.quarantine_capacity;
            self.count -= 1;
        }
        self.quarantine[(self.head + self.count) % self.quarantine_capacity] = freed;
        self.count += 1;
        self.unlock();
        if (evicted) |old| unmapSpan(.of(old.start, old.len));
    }

    /// Makes room for one more live allocation, and maps the quarantine on
    /// first use. Returns false if the OS refuses the memory.
    fn reserve(self: *GuardAllocator) bool {
        if (self.quarantine.len < self.quarantine_capacity) {
            self.quarantine = mapTable(Freed, self.quarantine_capacity) orelse return false;
        }
        if ((self.live_count + 1) * 2 <= self.live.len) return true;
        const new_len = @max(self.live.len * 2, std.heap.pageSize() / @sizeOf(Live));
        const new = mapTable(Live, new_len) orelse return false;
        const old = self.live;
        self.live = new;
        for (old) |entry| if (entry.start != 0) self.livePlace(entry);
        unmapTable(Live, old);
        return true;
    }

    fn home(self: *const GuardAllocator, start: usize) usize {
        return @as(usize, @truncate(std.hash.int(start))) & (self.live.len - 1);
    }

    fn livePlace(self: *GuardAllocator, entry: Live) void {
        var i = self.home(entry.start);
        while (self.live[i].start != 0) i = (i + 1) & (self.live.len - 1);
        self.live[i] = entry;
    }

    pub fn liveFind(self: *const GuardAllocator, start: usize) ?usize {
        if (self.live.len == 0) return null;
        var i = self.home(start);
        while (self.live[i].start != 0) : (i = (i + 1) & (self.live.len - 1)) {
            if (self.live[i].start == start) return i;
        }
        return null;
    }

    /// Backward-shift deletion: keeps every probe chain unbroken without
    /// tombstones.
    fn liveRemove(self: *GuardAllocator, index: usize) void {
        const mask = self.live.len - 1;
        var hole = index;
        var j = index;
        while (true) {
            j = (j + 1) & mask;
            if (self.live[j].start == 0) break;
            const k = self.home(self.live[j].start);
            // An entry whose home lies cyclically in (hole, j] cannot move.
            const stays = if (hole < j) hole < k and k <= j else hole < k or k <= j;
            if (stays) continue;
            self.live[hole] = self.live[j];
            hole = j;
        }
        self.live[hole].start = 0;
        self.live_count -= 1;
    }

    fn quarantineFind(self: *const GuardAllocator, start: usize) ?*const Freed {
        for (0..self.count) |i| {
            const freed = &self.quarantine[(self.head + i) % self.quarantine_capacity];
            if (freed.start == start) return freed;
        }
        return null;
    }

    fn mapTable(comptime T: type, n: usize) ?[]T {
        const map = posix.mmap(
            null,
            std.mem.alignForward(usize, n * @sizeOf(T), std.heap.pageSize()),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return null;
        return @as([*]T, @ptrCast(@alignCast(map.ptr)))[0..n];
    }

    fn unmapTable(comptime T: type, table: []T) void {
        if (table.len == 0) return;
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(table.ptr));
        posix.munmap(ptr[0..std.mem.alignForward(usize, table.len * @sizeOf(T), std.heap.pageSize())]);
    }

    fn unmapSpan(span: Span) void {
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(span.base);
        posix.munmap(ptr[0..span.total()]);
    }

    /// Makes a page range inaccessible.
    fn protect(base: usize, len: usize) void {
        const failed = if (builtin.link_libc or builtin.os.tag != .linux)
            std.c.mprotect(@ptrFromInt(base), len, .{}) != 0
        else
            std.os.linux.errno(std.os.linux.mprotect(@ptrFromInt(base), len, .{})) != .SUCCESS;
        if (failed) @panic("guard: mprotect failed");
    }

    /// Handles SIGSEGV and SIGBUS by printing one line to stderr that says
    /// what the faulting address is to this allocator: inside a freed
    /// allocation (use after free or double free), on the guard page before
    /// or after a live or freed allocation (underrun or overrun), or not
    /// memory it manages. For freed memory in Debug builds, the stack that
    /// freed it follows. The signal then goes to the handler that was
    /// installed before this call, by default Zig's, which prints the usual
    /// message and stack trace and aborts.
    ///
    /// Reports on this allocator only; a later call on another allocator
    /// redirects the reports to that one. `deinit` restores the previous
    /// handlers. Not safe to call concurrently with itself or `deinit`.
    pub fn installFaultHandler(self: *GuardAllocator) void {
        if (fault_reporter.watched.swap(self, .acq_rel) != null) return;
        const act: posix.Sigaction = .{
            .handler = .{ .sigaction = fault_reporter.handle },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.SIGINFO | posix.SA.ONSTACK | posix.SA.RESETHAND,
        };
        for (fault_reporter.signals, &fault_reporter.previous) |sig, *old| posix.sigaction(sig, &act, old);
    }

    fn uninstallFaultHandler() void {
        for (fault_reporter.signals, &fault_reporter.previous) |sig, *old| posix.sigaction(sig, old, null);
        fault_reporter.watched.store(null, .release);
    }

    const Report = struct {
        line: []const u8,
        free_trace: []usize,
    };

    /// Classifies a faulting address against the quarantine and the live
    /// table. Formats into `buf` and copies any free trace into `trace`, so
    /// the result does not refer to allocator state.
    pub fn describe(self: *const GuardAllocator, addr: usize, buf: []u8, trace: *[free_trace_frames]usize) Report {
        const page = std.heap.pageSize();
        for (0..self.count) |i| {
            const freed = &self.quarantine[(self.head + i) % self.quarantine_capacity];
            const span: Span = .of(freed.start, freed.len);
            if (addr < span.base or addr >= span.base + span.total()) continue;
            const kind = if (addr < span.data)
                "heap buffer underrun"
            else if (addr >= span.end)
                "heap buffer overrun"
            else
                "use after free (or double free)";
            const trace_len = @min(freed.trace_len, free_trace_frames);
            @memcpy(trace[0..trace_len], freed.trace[0..trace_len]);
            return .{
                .line = format(buf, "guard: {s}: address 0x{x} is at offset {d} of a freed {d}-byte allocation at 0x{x}", .{
                    kind, addr, offset(addr, freed.start), freed.len, freed.start,
                }),
                .free_trace = trace[0..trace_len],
            };
        }
        for (self.live) |entry| {
            if (entry.start == 0) continue;
            const span: Span = .of(entry.start, entry.len);
            if (addr < span.base or addr >= span.end + page) continue;
            const line = if (addr < span.data or addr >= span.end)
                format(buf, "guard: heap buffer {s}: address 0x{x} is at offset {d} of a {d}-byte allocation at 0x{x}", .{
                    if (addr < span.data) "underrun" else "overrun", addr, offset(addr, entry.start), entry.len, entry.start,
                })
            else
                format(buf, "guard: address 0x{x} is at offset {d} of a live {d}-byte allocation at 0x{x}, not on a guard page", .{
                    addr, offset(addr, entry.start), entry.len, entry.start,
                });
            return .{ .line = line, .free_trace = trace[0..0] };
        }
        return .{
            .line = format(buf, "guard: address 0x{x} is not in memory managed by this GuardAllocator", .{addr}),
            .free_trace = trace[0..0],
        };
    }

    fn offset(addr: usize, start: usize) isize {
        return @bitCast(addr -% start);
    }

    fn format(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(buf, fmt, args) catch buf;
    }

    /// What the fault handler prints when it cannot lock the allocator.
    /// No table walk: a resize on another thread may have unmapped it.
    pub fn busyFaultLine(buf: []u8, addr: usize) []const u8 {
        return format(buf, "guard: fault at 0x{x}; allocator lock busy\n", .{addr});
    }

    pub const fault_reporter = struct {
        var watched: std.atomic.Value(?*GuardAllocator) = .init(null);
        pub var previous: [signals.len]posix.Sigaction = undefined;
        const signals = [_]posix.SIG{ .SEGV, .BUS };

        pub fn handle(sig: posix.SIG, info: *const posix.siginfo_t, _: ?*anyopaque) callconv(.c) void {
            // Put the previous handlers back first: a fault from here on,
            // including one in this function, goes straight to them.
            for (signals, &previous) |s, *old| posix.sigaction(s, old, null);
            if (watched.load(.acquire)) |self| report(self, address(info));
            // Returning re-runs the faulting access, which now reaches the
            // previous handler with the original context. A signal sent by
            // a process has no access to re-run, so it is sent again.
            const from_kernel = info.code > 0 and info.code < 0x10000;
            if (!from_kernel) posix.raise(sig) catch {};
        }

        fn report(self: *GuardAllocator, addr: usize) void {
            var buf: [256]u8 = undefined;
            var trace: [free_trace_frames]usize = undefined;
            // The fault may have happened with the lock held. A failed try
            // must not walk the tables: another thread can unmap them while
            // growing the live set, and a second fault would hide this one.
            const locked = self.tryAcquire(1 << 20);
            if (!locked) {
                const line = busyFaultLine(&buf, addr);
                _ = posix.system.write(2, line.ptr, line.len);
                return;
            }
            const r = self.describe(addr, &buf, &trace);
            self.unlock();

            const stderr = std.debug.lockStderr(&.{}).terminal();
            defer std.debug.unlockStderr();
            stderr.writer.print("{s}\n", .{r.line}) catch return;
            if (r.free_trace.len == 0) return;
            stderr.writer.writeAll("freed at:\n") catch return;
            std.debug.writeStackTrace(&.{
                .return_addresses = r.free_trace,
                .skipped = if (r.free_trace.len < free_trace_frames) .none else .unknown,
            }, stderr) catch return;
        }

        fn address(info: *const posix.siginfo_t) usize {
            return switch (builtin.os.tag) {
                .linux => @intFromPtr(info.fields.sigfault.addr),
                .netbsd => @intFromPtr(info.info.reason.fault.addr),
                .openbsd => @intFromPtr(info.data.fault.addr),
                .illumos => @intFromPtr(info.reason.fault.addr),
                else => @intFromPtr(info.addr),
            };
        }
    };
};
