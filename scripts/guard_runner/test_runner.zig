//! A test runner that puts every `std.testing.allocator` allocation on its
//! own guarded pages, with no changes to the tests themselves.
//!
//! `zig build unit -Dguard-tests` (or `test-bin -Dguard-tests`) selects it;
//! see docs/contributing-checks.md.
//!
//! The name of each test is printed before it runs, so a fault can be tied
//! to the test that caused it. A fault is explained by the guard
//! allocator's fault reporter before the usual crash output. Leak checking is unchanged.
//!
//! `std.testing.allocator` keeps its own metadata after each allocation,
//! between the allocation and the guard page. By default it records no
//! stack traces, which keeps that gap at its minimum (a 32-byte trailer in
//! Debug and ReleaseSafe, 24 in ReleaseFast, after padding to 8 bytes). Leaks are still counted and reported, but without the
//! place they were allocated. Pass `--leak-traces` to record those, at the
//! cost of 64 more bytes before the guard page.
//!
//! A fault ends the process. To carry on past it, run the test binary again
//! with `--start=N`, where N is the number printed for the next test.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const GuardAllocator = @import("guard.zig").GuardAllocator;

pub const std_options: std.Options = .{ .logFn = log };

var guard: GuardAllocator = .init;
var log_err_count: std.atomic.Value(usize) = .init(0);

/// Frames recorded per allocation with `--leak-traces`, the same as
/// `std.heap.SafeAllocator`'s Debug default.
const leak_trace_frames = 7;

pub fn main(init: std.process.Init.Minimal) void {
    const tests = builtin.test_functions;
    var ok: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    var leaked: usize = 0;

    var args_buffer: [16 * 1024]u8 = undefined;
    var args_fba: std.heap.FixedBufferAllocator = .init(&args_buffer);
    var start: usize = 1;
    var leak_traces = false;
    if (init.args.toSlice(args_fba.allocator())) |args| {
        for (args) |arg| {
            if (std.mem.startsWith(u8, arg, "--start=")) {
                start = std.fmt.parseInt(usize, arg["--start=".len..], 10) catch 1;
            } else if (std.mem.eql(u8, arg, "--leak-traces")) {
                leak_traces = true;
            }
        }
    } else |_| {}

    guard.installFaultHandler();

    for (tests, 0..) |t, i| {
        if (i + 1 < start) continue;
        testing.allocator_instance = .init(guard.allocator(), .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
            .stack_trace_frames = if (leak_traces) leak_trace_frames else 0,
        });
        // Treat every allocation as "large", so each one is requested from
        // the guard allocator on its own instead of sharing a bucket.
        testing.allocator_instance.large_alloc_threshold = 0;
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        testing.log_level = .warn;
        testing.environ = init.environ;

        std.debug.print("{d}/{d} {s}...", .{ i + 1, tests.len, t.name });
        if (t.func()) |_| {
            ok += 1;
            std.debug.print("OK\n", .{});
        } else |err| switch (err) {
            error.SkipZigTest => {
                skipped += 1;
                std.debug.print("SKIP\n", .{});
            },
            else => {
                failed += 1;
                std.debug.print("FAIL ({t})\n", .{err});
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }

        testing.io_instance.deinit();
        if (testing.allocator_instance.deinit() != 0) {
            leaked += 1;
            std.debug.print("LEAK in {s}\n", .{t.name});
            if (!leak_traces and leaked == 1) {
                std.debug.print("guard: run the test binary with --leak-traces --start={d} to see where the leaked memory was allocated\n", .{i + 1});
            }
        }
    }

    const logged = log_err_count.load(.monotonic);
    std.debug.print("{d} passed; {d} skipped; {d} failed; {d} leaked; {d} errors logged.\n", .{
        ok, skipped, failed, leaked, logged,
    });
    if (failed != 0 or leaked != 0 or logged != 0) std.process.exit(1);
}

pub fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) <= @backingInt(std.log.Level.err)) _ = log_err_count.fetchAdd(1, .monotonic);
    if (@backingInt(level) <= @backingInt(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
    }
}
