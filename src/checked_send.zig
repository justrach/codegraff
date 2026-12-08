//! Compile-time checks for values handed to another thread, and `spawn`.
//!
//! The rules, for a value of type `T` moved to another thread (`isSend`):
//!
//! * Values without pointers are fine: integers, floats, bools, enums, error
//!   sets, and structs, unions, arrays, optionals and error unions of them.
//! * A const pointer or slice is fine when what it points to is.
//! * A mutable pointer or slice is fine only when every thread may use the
//!   pointee at once (`isSync`): a `checked.Mutex` or `checked.RwLock` of
//!   sendable data, a `std.atomic.Value`, a `checked.threaded.Heap`, or a struct or array made only of those.
//! * Handles from `checked.threaded` (`Box`, `Buf`, `Ref`, `BufRef`, `Region`,
//!   `RegionRef`, `RegionSlice`, `Arc`) are fine when their contents are:
//!   their thread is checked at run time, see `transfer`, `claim` and
//!   `share`. `Mutex` and `RwLock` likewise. Handles from `checked.Heap`,
//!   which has no thread support, and a `*checked.Heap`, are refused.
//! * Borrow guards and lock guards are not: they hold raw pointers into data
//!   borrowed or locked on this thread.
//! * `*anyopaque`, opaque types and async frames cannot be checked and are
//!   refused.
//! * Function pointers are fine.
//!
//! A type can decide for itself with `pub const checked_send = true;` (or
//! `false`), and declare that it is safe to use through a mutable pointer
//! from many threads at once with `pub const checked_sync = true;`. Neither is
//! checked: they are trusted declarations.
const std = @import("std");

/// What a checked type is, for the checks below.
pub const Kind = enum { handle, region, region_handle, borrow_guard, mutex, rwlock, lock_guard, arc };

/// True when a `T` can be moved to another thread without bringing along
/// unsynchronized access to memory this thread can still reach.
pub fn isSend(comptime T: type) bool {
    @setEvalBranchQuota(100_000);
    return comptime sendIssue(T, "value", &.{}, &.{}) == null;
}

/// Why `T` is not `isSend`, or null.
pub fn problem(comptime T: type) ?[]const u8 {
    @setEvalBranchQuota(100_000);
    return comptime sendIssue(T, "value", &.{}, &.{});
}

/// True when many threads may use one `T` through a mutable pointer at once.
pub fn isSync(comptime T: type) bool {
    @setEvalBranchQuota(100_000);
    return comptime syncIssue(T, "value", &.{}) == null;
}

/// Wraps a value that `spawn` cannot verify, such as a thread-safe
/// `std.mem.Allocator` or a `std.Io`, and vouches that it is safe to send.
/// Nothing about `value` is checked.
pub fn AssumeSend(comptime T: type) type {
    return struct {
        value: T,
        pub const checked_send = true;
    };
}

pub fn assumeSend(value: anytype) AssumeSend(@TypeOf(value)) {
    return .{ .value = value };
}

/// `std.Thread.spawn`, after checking at compile time that every argument
/// `isSend`. A failure names the argument and the field path that carries
/// the unsynchronized state. Parameters with a declared type are checked as
/// that type, `anytype` parameters as the argument's type.
pub fn spawn(config: std.Thread.SpawnConfig, comptime function: anytype, args: anytype) std.Thread.SpawnError!std.Thread {
    comptime checkArgs(@TypeOf(function), @TypeOf(args));
    return std.Thread.spawn(config, function, args);
}

fn checkArgs(comptime F: type, comptime Args: type) void {
    @setEvalBranchQuota(100_000);
    const Fn = switch (@typeInfo(F)) {
        .pointer => |p| p.child,
        else => F,
    };
    const params = @typeInfo(Fn).@"fn".param_types;
    const fields = @typeInfo(Args).@"struct".field_types;
    for (fields, 0..) |field, i| {
        const T = if (i < params.len) params[i] orelse field else field;
        const path = std.fmt.comptimePrint("args[{d}]", .{i});
        if (sendIssue(T, path, &.{}, &.{})) |issue| @compileError("checked.spawn: " ++ issue);
    }
}

fn isContainer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

fn kindOf(comptime T: type) ?Kind {
    if (!isContainer(T) or !@hasDecl(T, "checked_kind")) return null;
    return T.checked_kind;
}

fn isAtomic(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!@hasField(T, "raw") or !@hasDecl(T, "fetchAdd") or !@hasDecl(T, "cmpxchgWeak")) return false;
    return T == std.atomic.Value(@FieldType(T, "raw"));
}

/// Types of `checked.Heap` without thread support never cross threads.
fn localIssue(comptime T: type, comptime path: []const u8) ?[]const u8 {
    if (!isContainer(T) or !@hasDecl(T, "checked_local") or !T.checked_local) return null;
    return named(path, T) ++ ", from a checked.Heap without thread support, whose allocations stay on one thread. Use checked.threaded to move or share allocations between threads";
}

fn seenBefore(comptime T: type, comptime seen: []const type) bool {
    for (seen) |S| if (S == T) return true;
    return false;
}

fn named(comptime path: []const u8, comptime T: type) []const u8 {
    return "`" ++ path ++ "` is `" ++ @typeName(T) ++ "`";
}

const remedy = "Pass a copy or a const pointer, keep the data in a checked.Mutex, RwLock or Arc, or vouch for it with checked.AssumeSend";

/// Where `kind`'s contents are reached, for messages.
fn contents(comptime path: []const u8, comptime kind: Kind) []const u8 {
    return path ++ switch (kind) {
        .mutex => ".lock()",
        .rwlock => ".write()",
        else => ".get()",
    };
}

fn sendIssue(comptime T: type, comptime path: []const u8, comptime seen_send: []const type, comptime seen_sync: []const type) ?[]const u8 {
    // Recursive types are judged by their other fields. The sync stack is
    // separate: a type already seen while checking Send is not synchronized.
    if (seenBefore(T, seen_send)) return null;
    const next = seen_send ++ [_]type{T};
    if (localIssue(T, path)) |issue| return issue;
    if (isContainer(T)) {
        if (@hasDecl(T, "checked_send"))
            return if (T.checked_send) null else named(path, T) ++ ", which declares `checked_send = false`";
        if (isAtomic(T)) return null;
    }
    if (kindOf(T)) |kind| return switch (kind) {
        .handle, .region_handle, .mutex, .rwlock, .arc => sendIssue(T.Child, contents(path, kind), next, seen_sync),
        .region => null,
        .borrow_guard, .lock_guard => named(path, T) ++
            ", a guard: guards hold raw pointers into data borrowed or locked on this thread. Borrow or lock again in the receiving thread",
    };
    switch (@typeInfo(T)) {
        .type, .void, .bool, .noreturn, .int, .float, .comptime_float, .comptime_int => return null,
        .undefined, .null, .enum_literal, .error_set, .@"enum", .@"fn" => return null,
        .optional => |o| return sendIssue(o.child, path ++ ".?", next, seen_sync),
        .array => |a| return sendIssue(a.child, path ++ "[_]", next, seen_sync),
        .vector => |v| return sendIssue(v.child, path ++ "[_]", next, seen_sync),
        .error_union => |e| return sendIssue(e.payload, path, next, seen_sync),
        .@"struct" => |s| {
            for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
                if (attrs.@"comptime") continue;
                if (sendIssue(F, path ++ "." ++ name, next, seen_sync)) |issue| return issue;
            }
            return null;
        },
        .@"union" => |u| {
            for (u.field_names, u.field_types) |name, F| {
                if (sendIssue(F, path ++ "." ++ name, next, seen_sync)) |issue| return issue;
            }
            return null;
        },
        .pointer => |p| {
            if (@typeInfo(p.child) == .@"fn") return null;
            if (p.child == anyopaque)
                return named(path, T) ++ ", which points to data the check cannot see. Wrap it in checked.AssumeSend if it is safe to share";
            const inner = if (p.size == .one) path ++ ".*" else path ++ "[_]";
            if (p.attrs.@"const") return sendIssue(p.child, inner, next, seen_sync);
            const issue = syncIssue(p.child, inner, seen_sync) orelse return null;
            if (issue.complete) return issue.text;
            return named(path, T) ++ ", a mutable " ++ (if (p.size == .slice) "slice of" else "pointer to") ++
                " data that is not synchronized (" ++ issue.text ++
                "): another thread could write through it while this one reads or writes. " ++ remedy;
        },
        .@"opaque" => return named(path, T) ++ ", an opaque type the check cannot see into. Wrap it in checked.AssumeSend if it is safe to share",
        .frame, .@"anyframe" => return named(path, T) ++ ", an async frame",
        .spirv => return named(path, T) ++ ", a SPIR-V handle",
    }
}

/// Why many threads may not use a `T` through one mutable pointer: either
/// the part that is plain data (`complete` false), or a full message.
const SyncIssue = struct { text: []const u8, complete: bool = false };

fn syncIssue(comptime T: type, comptime path: []const u8, comptime seen: []const type) ?SyncIssue {
    if (seenBefore(T, seen)) return null;
    const next = seen ++ [_]type{T};
    if (localIssue(T, path)) |issue| return .{ .text = issue, .complete = true };
    if (isContainer(T)) {
        if (@hasDecl(T, "checked_sync"))
            return if (T.checked_sync) null else .{ .text = named(path, T) ++ ", which declares `checked_sync = false`" };
        if (isAtomic(T)) return null;
    }
    if (kindOf(T)) |kind| return switch (kind) {
        .mutex, .rwlock => if (sendIssue(T.Child, contents(path, kind), &.{}, next)) |issue| .{ .text = issue, .complete = true } else null,
        else => .{ .text = named(path, T) },
    };
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
                if (attrs.@"comptime") continue;
                if (syncIssue(F, path ++ "." ++ name, next)) |issue| return issue;
            }
            return null;
        },
        .array => |a| return syncIssue(a.child, path ++ "[_]", next),
        .void => return null,
        else => return .{ .text = named(path, T) },
    }
}

const testing = std.testing;

test "plain values and const pointers are sendable" {
    const Point = struct { x: i32, y: i32, tag: enum { a, b }, name: []const u8 };
    try testing.expect(isSend(u32));
    try testing.expect(isSend(Point));
    try testing.expect(isSend(?[4]Point));
    try testing.expect(isSend(*const Point));
    try testing.expect(isSend([]const []const u8));
    try testing.expect(isSend(*const fn () void));
    try testing.expect(isSend(error{Oops}!u8));
    try testing.expect(isSend(*std.atomic.Value(u32)));
}

test "a recursive mutable pointer is not sendable" {
    const Node = struct { value: u32, next: ?*@This() };
    const ConstNode = struct { value: u32, next: ?*const @This() };
    try testing.expect(!isSend(Node));
    try testing.expect(!isSync(Node));
    try testing.expect(isSend(ConstNode));
    try testing.expect(!isSend(*Node));
}

test "mutable pointers to plain data are not" {
    const Holder = struct { items: []u8 };
    try testing.expect(!isSend(*u32));
    try testing.expect(!isSend([]u8));
    try testing.expect(!isSend([*]u8));
    try testing.expect(!isSend(*anyopaque));
    try testing.expect(!isSend(*const anyopaque));
    try testing.expect(!isSend(Holder));
    try testing.expect(!isSend(*const Holder)); // reaches a mutable slice
    try testing.expect(!isSend(?*u32));
    try testing.expect(!isSend(std.mem.Allocator));
}

test "sync types may be shared through mutable pointers" {
    const Both = struct { hits: std.atomic.Value(u64), flags: [2]std.atomic.Value(bool) };
    const Mixed = struct { hits: std.atomic.Value(u64), plain: u64 };
    try testing.expect(isSync(Both));
    try testing.expect(isSend(*Both));
    try testing.expect(!isSync(Mixed));
    try testing.expect(!isSend(*Mixed));
    try testing.expect(!isSync(u32));
}

test "opt-ins are trusted, both ways" {
    const Trusted = struct {
        p: *u32,
        pub const checked_send = true;
    };
    const Refused = struct {
        pub const checked_send = false;
    };
    const SyncCell = struct {
        v: u32,
        pub const checked_sync = true;
    };
    try testing.expect(isSend(Trusted));
    try testing.expect(!isSend(Refused));
    try testing.expect(isSend(*SyncCell));
    try testing.expect(isSend(AssumeSend(std.mem.Allocator)));
}

test "recursive types are judged by their other fields" {
    const Node = struct { value: u32, next: ?*const @This() };
    const Bad = struct { value: *u32, next: ?*const @This() };
    try testing.expect(isSend(Node));
    try testing.expect(!isSend(Bad));
}

test "std's type-erased interfaces need a voucher" {
    try testing.expect(!isSend(std.Io));
    try testing.expect(isSend(AssumeSend(std.Io)));
}
