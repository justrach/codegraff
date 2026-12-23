//! Shared CA-bundle warming for HTTP and WSS.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Bundle = std.crypto.Certificate.Bundle;

/// Process-lifetime bundle. Always `page_allocator` so a test GPA cannot
/// free it while a later WSS dial still holds the pointer.
var process_ca: Bundle = .empty;
var process_ca_rw: Io.RwLock = .init;
var process_ca_init: Io.Mutex = .init;
var process_ca_ready = std.atomic.Value(bool).init(false);

/// Test seam: how many times the process bundle actually hit the disk.
pub var process_ca_rescans: u32 = 0;

/// Test seam: scan as a host whose certificate store is empty.
pub var empty_host_for_test: std.atomic.Value(bool) = .init(false);

/// `Bundle.rescan` succeeds with zero certificates when a Linux host has no
/// CA store, so callers must look at what it found, not only at its error.
fn scanHost(bundle: *Bundle, gpa: std.mem.Allocator, io: Io, now: Io.Timestamp) !void {
    try bundle.rescan(gpa, io, now);
    if (builtin.is_test and empty_host_for_test.load(.acquire)) {
        bundle.map.clearRetainingCapacity();
        bundle.bytes.clearRetainingCapacity();
    }
}

/// Nothing in `bundle` can verify a server. Never true on Windows, where std
/// also asks the OS, which can fetch a root the store does not hold yet.
fn empty(bundle: *const Bundle) bool {
    return std.crypto.Certificate.Chain == void and bundle.map.count() == 0;
}

/// True once `client` has scanned the host store and found no usable root
/// certificate. False before its first scan.
pub fn noRoots(client: *std.http.Client) bool {
    client.ca_bundle_lock.lockSharedUncancelable(client.io);
    defer client.ca_bundle_lock.unlockShared(client.io);
    return client.now != null and empty(&client.ca_bundle);
}

pub fn processCa() *Bundle {
    return &process_ca;
}

pub fn processCaLock() *Io.RwLock {
    return &process_ca_rw;
}

/// Scan the host CA store once. Later WSS reconnects reuse the same bytes. An
/// empty store is reported and scanned again next time, so installing the
/// certificates does not need a restart.
pub fn ensureProcessCa(io: Io) !void {
    if (process_ca_ready.load(.acquire)) return;
    process_ca_init.lockUncancelable(io);
    defer process_ca_init.unlock(io);
    if (process_ca_ready.load(.acquire)) return;
    const now = Io.Clock.real.now(io);
    scanHost(&process_ca, std.heap.page_allocator, io, now) catch return error.HandshakeFailed;
    process_ca_rescans += 1;
    if (empty(&process_ca)) return error.TlsRootCertificatesMissing;
    process_ca_ready.store(true, .release);
}

pub fn forgetProcessCaForTest() void {
    if (builtin.is_test) process_ca_ready.store(false, .release);
}

/// Pre-load the shared HTTP client's CA bundle single-threaded so concurrent
/// agents never race Zig's lazy first-connect rescan. Also warms the process
/// bundle so the first WSS dial does not pay a second disk walk.
pub fn prewarmCaBundle(client: *std.http.Client, gpa: std.mem.Allocator, io: Io) !void {
    const now = Io.Clock.real.now(io);
    try scanHost(&client.ca_bundle, gpa, io, now);
    client.now = now;
    ensureProcessCa(io) catch return;
}

/// Warm off the launch critical path. Outbound users wait on
/// `http.g_client_ready`, so prompt painting can overlap the scan safely.
pub fn prewarmCaBundleTask(client: *std.http.Client, gpa: std.mem.Allocator, io: Io, ready: *Io.Event, failed: *std.atomic.Value(bool)) void {
    defer ready.set(io);
    prewarmCaBundle(client, gpa, io) catch failed.store(true, .release);
}
