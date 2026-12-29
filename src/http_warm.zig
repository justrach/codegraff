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

fn seedProcessCaFrom(io: Io, source: *const Bundle) void {
    if (process_ca_ready.load(.acquire) or empty(source)) return;
    process_ca_init.lockUncancelable(io);
    defer process_ca_init.unlock(io);
    if (process_ca_ready.load(.acquire)) return;
    const alloc = std.heap.page_allocator;
    var tmp: Bundle = .empty;
    tmp.bytes.appendSlice(alloc, source.bytes.items) catch return;
    tmp.map.ensureTotalCapacityContext(alloc, source.map.count(), .{ .cb = &tmp }) catch {
        tmp.deinit(alloc);
        return;
    };
    var it = source.map.iterator();
    while (it.next()) |entry| {
        tmp.map.putAssumeCapacityNoClobberContext(entry.key_ptr.*, entry.value_ptr.*, .{ .cb = &tmp });
    }
    {
        process_ca_rw.lockUncancelable(io);
        defer process_ca_rw.unlock(io);
        process_ca.deinit(alloc);
        process_ca = tmp;
    }
    process_ca_rescans += 1;
    process_ca_ready.store(true, .release);
}

/// Pre-load the shared HTTP client's CA bundle single-threaded so concurrent
/// agents never race Zig's lazy first-connect rescan. Clones that bundle into
/// the process-wide WSS bundle so startup scans the host CA store once.
pub fn prewarmCaBundle(client: *std.http.Client, gpa: std.mem.Allocator, io: Io) !void {
    const now = Io.Clock.real.now(io);
    try scanHost(&client.ca_bundle, gpa, io, now);
    client.now = now;
    seedProcessCaFrom(io, &client.ca_bundle);
}

/// Clone the already-warmed process CA bundle into `client` without
/// rescanning the host store. Returns immediately when not warmed yet.
pub fn seedClientCa(client: *std.http.Client, gpa: std.mem.Allocator, io: Io) void {
    if (!process_ca_ready.load(.acquire)) return;
    process_ca_rw.lockSharedUncancelable(io);
    defer process_ca_rw.unlockShared(io);
    if (empty(&process_ca)) return;
    var tmp: Bundle = .empty;
    tmp.bytes.appendSlice(gpa, process_ca.bytes.items) catch return;
    tmp.map.ensureTotalCapacityContext(gpa, process_ca.map.count(), .{ .cb = &tmp }) catch {
        tmp.deinit(gpa);
        return;
    };
    var it = process_ca.map.iterator();
    while (it.next()) |entry| {
        tmp.map.putAssumeCapacityNoClobberContext(entry.key_ptr.*, entry.value_ptr.*, .{ .cb = &tmp });
    }
    client.ca_bundle.deinit(gpa);
    client.ca_bundle = tmp;
    client.now = Io.Clock.real.now(io);
}

/// Warm off the launch critical path. Outbound users wait on
/// `http.g_client_ready`, so prompt painting can overlap the scan safely.
pub fn prewarmCaBundleTask(client: *std.http.Client, gpa: std.mem.Allocator, io: Io, ready: *Io.Event, failed: *std.atomic.Value(bool)) void {
    defer ready.set(io);
    prewarmCaBundle(client, gpa, io) catch failed.store(true, .release);
}

test "seedClientCa copies the warmed bundle without rescanning" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var src: std.http.Client = .{ .allocator = gpa, .io = io };
    defer src.deinit();
    try prewarmCaBundle(&src, gpa, io);
    const rescans_before = process_ca_rescans;
    var dst: std.http.Client = .{ .allocator = gpa, .io = io };
    defer dst.deinit();
    seedClientCa(&dst, gpa, io);
    if (process_ca_ready.load(.acquire)) {
        try std.testing.expectEqual(rescans_before, process_ca_rescans);
        try std.testing.expect(dst.now != null);
        try std.testing.expectEqual(process_ca.map.count(), dst.ca_bundle.map.count());
    }
}
