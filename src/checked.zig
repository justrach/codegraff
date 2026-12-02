//! Checked types: runtime checks for memory and thread mistakes that Zig's
//! safe build modes do not catch.
//!
//! * `Heap` hands out checked handles instead of raw pointers: `Box(T)`
//!   (owning, one value), `Ref(T)` (non-owning), `Buf(T)` / `BufRef(T)` (a
//!   run of values), and arenas (`Region`, with `RegionRef` / `RegionSlice`).
//!   Every access through a handle is verified, so use after free, double
//!   free, a view held across `Buf.resize` or `Region.reset`, out-of-bounds
//!   `at(i)` and conflicting borrows are reported, with the stack traces of
//!   the allocation and the free. `borrow()` (any number, read-only) and
//!   `borrowMut()` (one, alone) return guards (`Shared(T)`, `Mut(T)`) that
//!   must be released. Each checking call has a `try` twin (`tryGet`,
//!   `tryBorrowMut`, `tryDestroy`, ...) that returns a `Violation` instead of
//!   panicking.
//! * `Mutex(T)` and `RwLock(T)` own the value they protect: it is reached
//!   only through the guard `lock`, `read` or `write` returns, and a guard
//!   used or released after release is `LockNotHeld`. They spin briefly and
//!   then yield; they never park, so keep their critical sections tiny and
//!   free of I/O.
//! * `Locked(T)` is the same idea over `std.Io.Mutex`: waiters park, so it
//!   may be held across I/O, and `Guard.wait` pairs it with a condition.
//! * `spawn` is `std.Thread.spawn` with a compile-time check (`isSend`) that
//!   no argument carries unsynchronized shared mutable state. `AssumeSend`
//!   vouches for a value the check cannot see into (an `Allocator`, an `Io`).
//!
//! `Heap` has no thread support. It costs nothing for it and, in Debug and
//! ReleaseSafe, reports any use from a thread other than the one that made
//! its first allocation. `checked.threaded` is the same API with thread
//! support: allocations move between threads with `transfer` / `claim`, are
//! shared with `share` (then reached through borrows only), and `Arc(T)`
//! counts shared ownership. The two APIs' types are distinct, so their
//! handles cannot be mixed by accident.
//!
//! Not covered: pointers taken from `get()`, `peek()`, a guard, or
//! `Region.allocator()` and kept past the call; globals and any memory not
//! reached through a handle or lock; and `checked_send` / `checked_sync` /
//! `AssumeSend` declarations, which are trusted. ThreadSanitizer
//! (`-Dsanitize-thread`, see docs/contributing-checks.md) covers the rest of
//! a test run's data races.
const core = @import("checked_core.zig");
const handles = @import("checked_handle.zig");
const regions = @import("checked_region.zig");
const state = @import("checked_state.zig");
const sync = @import("checked_sync.zig");
const send = @import("checked_send.zig");

const local = handles.Handles(false);
const local_regions = regions.Regions(false);

pub const Heap = core.Core(false).Heap;
pub const Violation = state.Violation;
pub const describe = state.describe;
pub const Box = local.Box;
pub const Ref = local.Ref;
pub const Buf = local.Buf;
pub const BufRef = local.BufRef;
pub const Shared = local.Shared;
pub const Mut = local.Mut;
pub const Region = local_regions.Region;
pub const RegionRef = local_regions.RegionRef;
pub const RegionSlice = local_regions.RegionSlice;
pub const Mutex = sync.Mutex;
pub const RwLock = sync.RwLock;
pub const Locked = @import("checked_locked.zig").Locked;
pub const spawn = send.spawn;
pub const isSend = send.isSend;
pub const isSync = send.isSync;
pub const AssumeSend = send.AssumeSend;
pub const assumeSend = send.assumeSend;
pub const threadId = @import("checked_thread.zig").current;

/// The checked types with thread support. Its `Heap` takes a lock around
/// allocation and free, keeps borrow state in atomics, and checks the owning
/// thread on every call, in every build mode; in exchange, allocations can be
/// moved with `transfer` / `claim`, shared with `share`, and counted with
/// `Arc`.
///
///     const checked = @import("checked.zig").threaded;
pub const threaded = struct {
    const api = handles.Handles(true);
    const api_regions = regions.Regions(true);

    pub const Heap = core.Core(true).Heap;
    pub const Violation = state.Violation;
    pub const Box = api.Box;
    pub const Ref = api.Ref;
    pub const Buf = api.Buf;
    pub const BufRef = api.BufRef;
    pub const Shared = api.Shared;
    pub const Mut = api.Mut;
    pub const Region = api_regions.Region;
    pub const RegionRef = api_regions.RegionRef;
    pub const RegionSlice = api_regions.RegionSlice;
    pub const Arc = api_regions.Arc;
    pub const Mutex = sync.Mutex;
    pub const RwLock = sync.RwLock;
    pub const Locked = @import("checked_locked.zig").Locked;
    pub const spawn = send.spawn;
    pub const isSend = send.isSend;
    pub const isSync = send.isSync;
    pub const AssumeSend = send.AssumeSend;
    pub const assumeSend = send.assumeSend;
    pub const threadId = @import("checked_thread.zig").current;
};

test {
    _ = @import("checked_thread.zig");
    _ = @import("checked_send.zig");
    _ = @import("checked_sync.zig");
    _ = @import("checked_locked.zig");
    _ = @import("checked_tests.zig");
    _ = @import("checked_thread_tests.zig");
    _ = @import("checked_stress_tests.zig");
}
