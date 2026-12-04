//! Compiles each snippet in scripts/checked_compile_fail against
//! src/checked.zig and checks that it is refused with the expected message,
//! or, for the control, accepted. `zig build test` runs it.
//!
//! Usage: check-checked-compile-errors <zig> <src/checked.zig> <snippet dir>
const std = @import("std");

const Case = struct {
    file: []const u8,
    /// Must all appear in the compiler's output, in this order. Empty means
    /// the snippet must compile.
    errors: []const []const u8,
};

const cases = [_]Case{
    .{ .file = "accepted.zig", .errors = &.{} },
    .{ .file = "mutable_pointer.zig", .errors = &.{"error: checked.spawn: `args[0]` is `*u64`, a mutable pointer to data that is not synchronized (`args[0].*` is `u64`)"} },
    .{ .file = "nested_slice.zig", .errors = &.{"error: checked.spawn: `args[0].out` is `[]u8`, a mutable slice of data that is not synchronized"} },
    .{ .file = "anytype_arg.zig", .errors = &.{"error: checked.spawn: `args[0]` is `[]u8`, a mutable slice"} },
    .{ .file = "lock_guard.zig", .errors = &.{"error: checked.spawn: `args[0]` is `checked_sync.Mutex(u32).Guard`, a guard"} },
    .{ .file = "box_of_pointer.zig", .errors = &.{"error: checked.spawn: `args[0].get()` is `*u32`, a mutable pointer"} },
    .{ .file = "allocator.zig", .errors = &.{ "error: checked.spawn: `args[0].ptr` is `*anyopaque`", "checked.AssumeSend" } },
    .{ .file = "mutable_mutex_contents.zig", .errors = &.{"error: checked.spawn: `args[0].*.lock()` is `[]u8`, a mutable slice"} },
    .{ .file = "opt_out.zig", .errors = &.{"error: checked.spawn: `args[0]` is `opt_out.Handle`, which declares `checked_send = false`"} },
    .{ .file = "local_box.zig", .errors = &.{"error: checked.spawn: `args[0]` is `checked_handle.Handles(false).Handle(u32,.one,true)`, from a checked.Heap without thread support"} },
    .{ .file = "local_share.zig", .errors = &.{"error: share() needs thread support: use checked.threaded"} },
    .{ .file = "local_arc.zig", .errors = &.{"error: Arc needs thread support: use checked.threaded"} },
    .{ .file = "arc_of_pointer.zig", .errors = &.{"error: checked.Arc(*u32): the value is shared between threads, but `value` is `*u32`, a mutable pointer"} },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: check-checked-compile-errors <zig> <src/checked.zig> <snippet dir>\n", .{});
        std.process.exit(2);
    }
    const zig = args[1];
    const checked_root = args[2];
    const dir = args[3];

    var failures: usize = 0;
    for (cases) |case| {
        const path = try std.fs.path.join(arena, &.{ dir, case.file });
        const result = try std.process.run(arena, init.io, .{ .argv = &.{
            zig,
            "test",
            "-fno-emit-bin",
            "--dep",
            "checked",
            try std.mem.concat(arena, u8, &.{ "-Mroot=", path }),
            try std.mem.concat(arena, u8, &.{ "-Mchecked=", checked_root }),
        } });
        const output = try std.mem.concat(arena, u8, &.{ result.stdout, result.stderr });
        const compiled = result.term == .exited and result.term.exited == 0;
        const problem: ?[]const u8 = if (case.errors.len == 0)
            (if (compiled) null else "expected it to compile")
        else if (compiled)
            "expected a compile error"
        else
            missing(case.errors, output);
        if (problem) |p| {
            failures += 1;
            std.debug.print("FAIL {s}: {s}\n----- output -----\n{s}\n------------------\n", .{ case.file, p, output });
        } else {
            std.debug.print("ok   {s}\n", .{case.file});
        }
    }
    if (failures != 0) {
        std.debug.print("{d} of {d} compile checks failed\n", .{ failures, cases.len });
        std.process.exit(1);
    }
}

fn missing(needles: []const []const u8, output: []const u8) ?[]const u8 {
    var at: usize = 0;
    for (needles) |needle| {
        const found = std.mem.indexOfPos(u8, output, at, needle) orelse return "expected error text missing or out of order";
        at = found + needle.len;
    }
    return null;
}
