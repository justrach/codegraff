//! The heap behind the checked handles: slot bookkeeping, the per-call
//! checks every handle runs (`admit`, `update`), and violation reports.
//! `Core(false)` has no thread support, `Core(true)` is the threaded heap.
//! The handle types live in `checked_handle.zig` and `checked_region.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const thread = @import("checked_thread.zig");
const word = @import("checked_state.zig");
const Violation = word.Violation;
const describe = word.describe;
const Trace = word.Trace;
const Kind = word.Kind;
const borrow_bits = word.borrow_bits;
const stateFor = word.stateFor;

/// The heap and the checks, with (`threaded`) or without thread support.
/// See `checked.threaded` for what each mode checks.
pub fn Core(comptime threaded: bool) type {
    return struct {
        const handles = @import("checked_handle.zig").Handles(threaded);
        const regions = @import("checked_region.zig").Regions(threaded);
        const Box = handles.Box;
        const Buf = handles.Buf;
        const Arc = regions.Arc;
        const Region = regions.Region;

        /// Whether thread ownership is checked. Without thread support the
        /// check is a safety check, compiled out of ReleaseFast and
        /// ReleaseSmall like Zig's own.
        pub const checks_thread = threaded or std.debug.runtime_safety;

        /// An atomic in the threaded API; a plain value with the same
        /// methods otherwise.
        pub fn Cell(comptime T: type) type {
            return if (threaded) std.atomic.Value(T) else thread.Plain(T);
        }

        /// The calling thread, as stored in `Slot.owner`.
        pub inline fn me() usize {
            return if (threaded) thread.current() else thread.pointer();
        }

        /// Bookkeeping for one allocation. Slots have stable addresses for the life
        /// of the `Heap`, which is what lets a stale handle be checked safely.
        pub const Slot = struct {
            heap: *Heap,
            state: Cell(u64) = .init(0),
            /// Bumped whenever the memory behind the slot stops being valid.
            gen: Cell(u64) = .init(0),
            /// The thread allowed to use the allocation, `thread.in_transit` or
            /// `thread.shared`. Changed only by the owning thread, or by `claim`.
            /// Always atomic: it is what another thread reads first.
            owner: std.atomic.Value(usize) = .init(thread.in_transit),
            kind: Kind = .free,
            ptr: [*]u8 = undefined,
            bytes: Cell(usize) = .init(0),
            alignment: Alignment = .@"1",
            next_free: ?*Slot = null,
            alloc_trace: Trace = .{},
            free_trace: Trace = .{},
        };

        /// Applies `next` to the slot's state and returns the state it replaced.
        /// `contended` says whether other threads may change the state too; when
        /// only the calling thread can, a plain store is enough.
        pub fn update(slot: *Slot, gen: u64, comptime next: fn (u64, u64) Violation!u64, contended: bool) Violation!u64 {
            var old = slot.state.load(.monotonic);
            if (!threaded) {
                // Every caller has already checked `gen` against `slot.gen`,
                // and no other thread changes either, so the state's copy of
                // the generation needs no second check.
                slot.state.store(try next(old, old >> 32), .monotonic);
                return old;
            }
            if (!contended) {
                slot.state.store(try next(old, gen), .monotonic);
                return old;
            }
            while (true) {
                const new = try next(old, gen);
                old = slot.state.cmpxchgWeak(old, new, .acq_rel, .monotonic) orelse return old;
            }
        }

        /// Checks that `gen` is current and that the calling thread may use the
        /// slot. Returns whether it is shared, in which case its state must change
        /// by compare-and-swap.
        pub fn admit(slot: *Slot, gen: u64) Violation!bool {
            if (!threaded) {
                // The thread first, so another thread reads nothing else.
                if (checks_thread and slot.owner.load(.monotonic) != me()) return error.WrongThread;
                if (slot.gen.load(.monotonic) != gen) return error.UseAfterFree;
                return false;
            }
            if (slot.gen.load(.monotonic) != gen) return error.UseAfterFree;
            const owner = slot.owner.load(.monotonic);
            if (owner == me()) return false;
            if (owner != thread.shared) return error.WrongThread;
            // An allocation stays shared until it is freed, so this reads `shared`
            // again and pairs with the release in `share`. If the slot was freed
            // and reused meanwhile, the state's generation check fails later.
            _ = slot.owner.load(.acquire);
            return true;
        }

        /// `admit` for slots that are never shared.
        pub fn admitOwned(slot: *Slot, gen: u64) Violation!void {
            _ = try admit(slot, gen);
        }

        /// `isAlive`. Without thread support, another thread asking is
        /// reported like any other use from that thread.
        pub fn isCurrent(slot: *Slot, gen: u64) bool {
            if (!threaded and checks_thread and slot.owner.load(.monotonic) != me()) fail(slot, gen, error.WrongThread);
            return slot.gen.load(.monotonic) == gen;
        }

        pub fn freeError(err: Violation) Violation {
            return if (err == error.UseAfterFree) error.DoubleFree else err;
        }

        pub fn needsThreads(comptime what: []const u8) void {
            if (!threaded) @compileError(what ++ " needs thread support: use checked.threaded (its Heap, Box, Buf and Region) instead of checked.Heap");
        }

        pub fn transferSlot(slot: *Slot, gen: u64) Violation!void {
            if (slot.gen.load(.monotonic) != gen) return error.UseAfterFree;
            if (slot.owner.load(.monotonic) != me()) return error.WrongThread;
            if (slot.state.load(.monotonic) & borrow_bits != 0) return error.BorrowConflict;
            slot.owner.store(thread.in_transit, .release);
        }

        pub fn claimSlot(slot: *Slot, gen: u64) Violation!void {
            if (slot.gen.load(.monotonic) != gen) return error.UseAfterFree;
            if (slot.owner.cmpxchgStrong(thread.in_transit, me(), .acquire, .monotonic)) |owner| {
                if (owner != me()) return error.WrongThread;
            }
        }

        pub fn shareSlot(slot: *Slot, gen: u64) Violation!void {
            if (slot.gen.load(.monotonic) != gen) return error.UseAfterFree;
            const owner = slot.owner.load(.monotonic);
            if (owner == thread.shared) return;
            if (owner != me()) return error.WrongThread;
            slot.owner.store(thread.shared, .release);
        }

        pub fn fail(slot: *Slot, gen: u64, err: Violation) noreturn {
            @branchHint(.cold);
            const heap = slot.heap;
            std.debug.print("\nchecked: {s}\n", .{describe(err)});
            if (!threaded and err == error.WrongThread) {
                // The slot's other fields belong to the heap's thread.
                heap.printHome();
                std.debug.print("  detected at:\n", .{});
                @panic("checked: memory safety violation");
            }
            heap.lock();
            const now = slot.gen.load(.monotonic);
            const owner = slot.owner.load(.monotonic);
            const alloc_trace = slot.alloc_trace;
            const free_trace = slot.free_trace;
            heap.unlock();
            if (err == error.WrongThread) thread.printOwnership(owner);
            // The slot still describes this handle's allocation unless it has been
            // recycled for a newer one since.
            if (now == gen or now == gen + 1) {
                std.debug.print("  allocated at:\n", .{});
                alloc_trace.dump();
                if (now != gen) {
                    std.debug.print("  freed or invalidated at:\n", .{});
                    free_trace.dump();
                }
            } else {
                std.debug.print("  (bookkeeping for this allocation has been recycled; no traces)\n", .{});
            }
            std.debug.print("  detected at:\n", .{});
            @panic("checked: memory safety violation");
        }

        const slots_per_chunk = 64;

        pub const Heap = struct {
            backing: Allocator,
            options: Options,
            /// Threaded: held around the slot table, the free list, trace
            /// updates and every call into `backing`, so `backing` need not
            /// be thread-safe.
            mutex: if (threaded) thread.SpinLock else void = if (threaded) .{} else {},
            /// Without thread support: the thread that made the first
            /// allocation, the only one allowed to use the heap.
            home: if (threaded) void else std.atomic.Value(usize) = if (threaded) {} else .init(0),
            home_os_id: if (threaded) void else std.atomic.Value(u64) = if (threaded) {} else .init(0),
            chunks: std.ArrayList([]Slot) = .empty,
            /// FIFO, so a freed slot keeps its traces as long as possible.
            free_head: ?*Slot = null,
            free_tail: ?*Slot = null,
            live: Cell(usize) = .init(0),

            /// With thread support, any number of threads may use one `Heap`
            /// at once. Without it, a `*Heap` cannot be sent to another thread.
            pub const checked_sync = true;
            pub const checked_local = !threaded;

            pub const Options = struct {
                /// Record a stack trace at every allocation and free.
                capture_traces: bool = true,
                /// Overwrite memory with 0xDD before returning it to the backing allocator.
                poison_on_free: bool = true,
            };

            /// The returned `Heap` must not be moved once handles exist: slots point
            /// back to it.
            pub fn init(backing: Allocator, options: Options) Heap {
                return .{ .backing = backing, .options = options };
            }

            /// Reports every allocation and region still live, frees them, and
            /// returns how many there were. All handles are invalid afterwards.
            /// No other thread may be using the heap.
            pub fn deinit(self: *Heap) usize {
                var leaks: usize = 0;
                for (self.chunks.items) |chunk| {
                    for (chunk) |*slot| {
                        if (slot.kind == .free) continue;
                        leaks += 1;
                        std.debug.print("\nchecked: leaked {s} ({d} bytes), allocated at:\n", .{
                            switch (slot.kind) {
                                .one => "Box",
                                .many => "Buf",
                                .region => "Region",
                                .arc => "Arc",
                                .free => unreachable,
                            },
                            slot.bytes.load(.monotonic),
                        });
                        slot.alloc_trace.dump();
                        self.releaseMemory(slot);
                    }
                }
                for (self.chunks.items) |chunk| self.backing.free(chunk);
                self.chunks.deinit(self.backing);
                self.* = undefined;
                return leaks;
            }

            /// Number of allocations and regions currently live.
            pub fn liveCount(self: *const Heap) usize {
                return self.live.load(.monotonic);
            }

            /// The new `Box` belongs to the calling thread.
            pub fn create(self: *Heap, comptime T: type, value: T) Allocator.Error!Box(T) {
                const slot = try self.acquire(.one, @sizeOf(T), .of(T), me(), @returnAddress());
                const p: *T = @ptrCast(@alignCast(slot.ptr));
                p.* = value;
                return .{ .slot = slot, .gen = slot.gen.load(.monotonic) };
            }

            /// Contents are undefined, as with `Allocator.alloc`. The new `Buf`
            /// belongs to the calling thread.
            pub fn alloc(self: *Heap, comptime T: type, n: usize) Allocator.Error!Buf(T) {
                const bytes = std.math.mul(usize, n, @sizeOf(T)) catch return error.OutOfMemory;
                const slot = try self.acquire(.many, bytes, .of(T), me(), @returnAddress());
                return .{ .slot = slot, .gen = slot.gen.load(.monotonic) };
            }

            pub fn dupe(self: *Heap, comptime T: type, src: []const T) Allocator.Error!Buf(T) {
                const slot = try self.acquire(.many, src.len * @sizeOf(T), .of(T), me(), @returnAddress());
                @memcpy(slot.ptr[0 .. src.len * @sizeOf(T)], std.mem.sliceAsBytes(src));
                return .{ .slot = slot, .gen = slot.gen.load(.monotonic) };
            }

            /// Creates `value` with one reference. Any thread may clone, use and
            /// release the result.
            pub fn arc(self: *Heap, comptime T: type, value: T) Allocator.Error!Arc(T) {
                needsThreads("Arc");
                const slot = try self.acquire(.arc, @sizeOf(T), .of(T), thread.shared, @returnAddress());
                const p: *T = @ptrCast(@alignCast(slot.ptr));
                p.* = value;
                const gen = slot.gen.load(.monotonic);
                slot.state.store(stateFor(gen) | 1, .release);
                return .{ .slot = slot, .gen = gen };
            }

            /// Opens an arena whose allocations are all invalidated together by
            /// `Region.reset` or `Region.deinit`. It belongs to the calling thread.
            pub fn region(self: *Heap) Allocator.Error!Region {
                const trace: Trace = .capture(self.options.capture_traces, @returnAddress());
                self.lock();
                defer self.unlock();
                const slot = try self.takeSlot();
                errdefer self.returnSlot(slot);
                const arena = try self.backing.create(std.heap.ArenaAllocator);
                arena.* = .init(if (threaded) self.lockedBacking() else self.backing);
                slot.kind = .region;
                slot.ptr = @ptrCast(arena);
                slot.bytes.store(0, .monotonic);
                slot.alloc_trace = trace;
                const gen = slot.gen.load(.monotonic);
                if (checks_thread) slot.owner.store(me(), .monotonic);
                slot.state.store(stateFor(gen), .monotonic);
                _ = self.live.fetchAdd(1, .monotonic);
                return .{ .slot = slot, .gen = gen };
            }

            /// Threaded: takes the heap's lock. Otherwise, in safe builds,
            /// checks that the calling thread is the heap's.
            fn lock(self: *Heap) void {
                if (threaded) return self.mutex.lock();
                if (!checks_thread) return;
                const home = self.home.load(.monotonic);
                if (home == me()) return;
                if (home == 0 and self.home.cmpxchgStrong(0, me(), .monotonic, .monotonic) == null) {
                    self.home_os_id.store(std.Thread.getCurrentId(), .monotonic);
                    return;
                }
                self.failHome();
            }

            fn failHome(self: *Heap) noreturn {
                @branchHint(.cold);
                std.debug.print("\nchecked: {s}\n", .{describe(error.WrongThread)});
                self.printHome();
                std.debug.print("  detected at:\n", .{});
                @panic("checked: memory safety violation");
            }

            fn unlock(self: *Heap) void {
                if (threaded) self.mutex.unlock();
            }

            fn printHome(self: *Heap) void {
                std.debug.print(
                    \\  this is a checked.Heap without thread support: it belongs to OS thread id {d}, which made its first allocation;
                    \\  use checked.threaded to use allocations from more than one thread
                    \\  this thread: OS thread id {d}
                    \\
                , .{ self.home_os_id.load(.monotonic), std.Thread.getCurrentId() });
            }

            fn acquire(self: *Heap, kind: Kind, bytes: usize, alignment: Alignment, owner: usize, ra: usize) Allocator.Error!*Slot {
                const trace: Trace = .capture(self.options.capture_traces, ra);
                self.lock();
                defer self.unlock();
                const slot = try self.takeSlot();
                errdefer self.returnSlot(slot);
                const ptr = self.backing.rawAlloc(@max(bytes, 1), alignment, ra) orelse return error.OutOfMemory;
                slot.kind = kind;
                slot.ptr = ptr;
                slot.bytes.store(bytes, .monotonic);
                slot.alignment = alignment;
                slot.alloc_trace = trace;
                if (checks_thread) slot.owner.store(owner, .monotonic);
                slot.state.store(stateFor(slot.gen.load(.monotonic)), .monotonic);
                _ = self.live.fetchAdd(1, .monotonic);
                return slot;
            }

            /// Requires `lock`.
            fn takeSlot(self: *Heap) Allocator.Error!*Slot {
                if (self.free_head == null) {
                    const chunk = try self.backing.alloc(Slot, slots_per_chunk);
                    errdefer self.backing.free(chunk);
                    try self.chunks.append(self.backing, chunk);
                    for (chunk) |*slot| {
                        slot.* = .{ .heap = self };
                        self.returnSlot(slot);
                    }
                }
                const slot = self.free_head.?;
                self.free_head = slot.next_free;
                if (self.free_head == null) self.free_tail = null;
                slot.next_free = null;
                slot.free_trace = .{};
                return slot;
            }

            /// Requires `lock`.
            fn returnSlot(self: *Heap, slot: *Slot) void {
                slot.kind = .free;
                slot.next_free = null;
                if (self.free_tail) |tail| tail.next_free = slot else self.free_head = slot;
                self.free_tail = slot;
            }

            /// Must not hold `lock`.
            fn releaseMemory(self: *Heap, slot: *Slot) void {
                switch (slot.kind) {
                    .free => unreachable,
                    .one, .many, .arc => {
                        const memory = slot.ptr[0..@max(slot.bytes.load(.monotonic), 1)];
                        if (self.options.poison_on_free) @memset(memory, 0xDD);
                        self.lock();
                        defer self.unlock();
                        self.backing.rawFree(memory, slot.alignment, @returnAddress());
                    },
                    .region => {
                        const arena: *std.heap.ArenaAllocator = @ptrCast(@alignCast(slot.ptr));
                        arena.deinit();
                        self.lock();
                        defer self.unlock();
                        self.backing.destroy(arena);
                    },
                }
            }

            /// Ends the slot's allocation for generation `gen`, whose state has
            /// already moved on: every outstanding handle goes stale.
            fn retire(self: *Heap, slot: *Slot, gen: u64, ra: usize) void {
                const trace: Trace = .capture(self.options.capture_traces, ra);
                slot.gen.store(gen + 1, .release);
                self.releaseMemory(slot);
                self.lock();
                defer self.unlock();
                slot.free_trace = trace;
                _ = self.live.fetchSub(1, .monotonic);
                self.returnSlot(slot);
            }

            fn setFreeTrace(self: *Heap, slot: *Slot, ra: usize) void {
                const trace: Trace = .capture(self.options.capture_traces, ra);
                self.lock();
                defer self.unlock();
                slot.free_trace = trace;
            }

            /// `backing`, called under `lock`. Regions' arenas allocate through it.
            fn lockedBacking(self: *Heap) Allocator {
                return .{ .ptr = self, .vtable = &.{
                    .alloc = lockedAlloc,
                    .resize = lockedResize,
                    .remap = lockedRemap,
                    .free = lockedFree,
                } };
            }

            fn lockedAlloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
                const self: *Heap = @ptrCast(@alignCast(ctx));
                self.lock();
                defer self.unlock();
                return self.backing.rawAlloc(len, alignment, ra);
            }

            fn lockedResize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
                const self: *Heap = @ptrCast(@alignCast(ctx));
                self.lock();
                defer self.unlock();
                return self.backing.rawResize(memory, alignment, new_len, ra);
            }

            fn lockedRemap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
                const self: *Heap = @ptrCast(@alignCast(ctx));
                self.lock();
                defer self.unlock();
                return self.backing.rawRemap(memory, alignment, new_len, ra);
            }

            fn lockedFree(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
                const self: *Heap = @ptrCast(@alignCast(ctx));
                self.lock();
                defer self.unlock();
                self.backing.rawFree(memory, alignment, ra);
            }
        };

        // Heap internals the handle types in the sibling files need. They
        // stay off `Heap` itself so its public surface is the documented API.
        pub fn heapRetire(heap: *Heap, slot: *Slot, gen: u64, ra: usize) void {
            heap.retire(slot, gen, ra);
        }

        pub fn heapReleaseMemory(heap: *Heap, slot: *Slot) void {
            heap.releaseMemory(slot);
        }

        pub fn heapSetFreeTrace(heap: *Heap, slot: *Slot, ra: usize) void {
            heap.setFreeTrace(slot, ra);
        }

        pub fn heapLockedAlloc(heap: *Heap, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            return Heap.lockedAlloc(heap, len, alignment, ra);
        }

        pub fn heapLockedFree(heap: *Heap, memory: []u8, alignment: Alignment, ra: usize) void {
            Heap.lockedFree(heap, memory, alignment, ra);
        }
    };
}
