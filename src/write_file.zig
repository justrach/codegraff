//! write_file (ADR 0231). Creates a file, or replaces one this worker has
//! already read, edited or written; replacing any other existing file takes
//! `replace: true`. The guard is what lets a model write a new file straight
//! away: without it a careful model spent a whole round trip checking that the
//! path was free. The result says what happened (created or replaced, and for
//! a .json path whether the content parses), so a successful write needs no
//! read-back either.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const tools = @import("tools.zig");
const approvals = @import("approvals.zig");
const codedbpro_paths = @import("codedbpro_paths.zig");
const edit_verify = @import("edit_verify.zig");
const syntax_note = @import("syntax_note.zig");

const guard = @import("file_guard.zig");

pub fn exec(ctx: tools.ToolCtx, input: std.json.Value) !tools.ToolOutput {
    return execWithRegistry(ctx, input, @import("formatters.zig").active);
}

pub fn execWithRegistry(ctx: tools.ToolCtx, input: std.json.Value, registry: @import("formatters.zig").Registry) !tools.ToolOutput {
    const gpa = ctx.gpa;
    const io = ctx.io;
    const raw_path = tools.strField(input, "path") orelse return tools.missingArg(gpa, "path");
    const path = codedbpro_paths.normalizeInCwd(io, ctx.agent_cwd, raw_path, false);
    const content = tools.strField(input, "content") orelse return tools.missingArg(gpa, "content");
    if (!approvals.confinedPath(path) or !approvals.noSymlinkEscape(io, path, ctx.agent_cwd)) return tools.outsideCwd(gpa, raw_path);
    if (approvals.protectsGitMetadata(path) or approvals.symlinkEntersGitMetadata(io, path, ctx.agent_cwd))
        return .{ .text = try gpa.dupe(u8, approvals.git_metadata_refusal), .is_error = true };
    if (approvals.protectsPlaybook(path)) return .{ .text = try gpa.dupe(u8, approvals.playbook_write_refusal), .is_error = true }; // ADR 0392: here too, for callers that skip the tool gate
    // #747: share sessionAbs with edit_file so a write cannot land in
    // posix cwd while the next edit looks at a stale display cwd.
    const resolved = try codedbpro_paths.sessionAbs(gpa, io, ctx.agent_cwd, path);
    defer gpa.free(resolved);
    const path_lock = guard.acquire(io, resolved);
    defer path_lock.unlock(io);
    // #179: an existing file keeps its mode (e.g. 0755) across the overwrite;
    // a brand-new file (prev_stat == null) keeps the default.
    const prev_stat = Io.Dir.cwd().statFile(io, resolved, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            if (edit_verify.fsErrorText(gpa, .write, path, err)) |t| return .{ .text = t, .is_error = true };
            return err;
        },
    };
    if (try path_lock.check(ctx, path, prev_stat, if (tools.json_args.flag(input, "replace")) .replace else .write)) |refused| return refused;
    if (ctx.snapshots) |snaps| if (!ctx.from_sub) {
        // capture the prior content (or absence) before overwriting, for /rewind.
        // beforeFromRead keeps a merely UNREADABLE file (over the cap, permissions)
        // distinct from a missing one — only the latter is a rewind-deletes-it.
        const before = tools.beforeFromRead(Io.Dir.cwd().readFileAlloc(io, resolved, gpa, .limited(4 * 1024 * 1024)));
        defer if (before == .content) gpa.free(before.content);
        if (edit_verify.drifted(io, resolved, prev_stat)) return guard.conflict(ctx, path);
        snaps.record(path, before);
    };
    const made_dir = writeCreating(io, resolved, content, prev_stat == null) catch |err| {
        if (err == error.PathAlreadyExists) return guard.conflict(ctx, path);
        if (edit_verify.fsErrorText(gpa, .write, path, err)) |t| return .{ .text = t, .is_error = true };
        return err;
    };
    @import("subagent_changes.zig").note(ctx, resolved);
    edit_verify.preserveMode(io, resolved, prev_stat);
    var formatted = try @import("formatters.zig").runner.run(registry, gpa, io, ctx.agent_cwd, path, resolved);
    defer formatted.deinit(gpa);
    if (!formatted.failed_restore) path_lock.committed(ctx, resolved);
    const final = formatted.bytes orelse content;
    const dir = if (made_dir) std.fs.path.dirname(path) else null;
    const text = try resultText(gpa, io, path, resolved, final, if (prev_stat) |st| st.size else null, dir, !formatted.failed_restore);
    return .{ .text = try formatted.appendNote(gpa, text), .is_error = formatted.failed_restore };
}

/// A new file whose directory is missing gets the directory first, as
/// `mkdir -p` would. Refusing it cost the model a second generation of the
/// whole content, which is most of what a large write costs. True when the
/// directory was made.
fn writeCreating(io: Io, resolved: []const u8, data: []const u8, new_file: bool) !bool {
    const opts: Io.Dir.WriteFileOptions = .{ .sub_path = resolved, .data = data, .flags = .{ .exclusive = new_file } };
    Io.Dir.cwd().writeFile(io, opts) catch |err| {
        if (err != error.FileNotFound or !new_file) return err;
        const parent = std.fs.path.dirname(resolved) orelse return err;
        try Io.Dir.cwd().createDirPath(io, parent);
        try Io.Dir.cwd().writeFile(io, opts);
        return true;
    };
    return false;
}

fn resultText(gpa: Allocator, io: Io, path: []const u8, resolved: []const u8, content: []const u8, prev_size: ?u64, made_dir: ?[]const u8, known_final: bool) ![]u8 {
    if (!known_final) return std.fmt.allocPrint(gpa, "wrote {s}; final bytes could not be verified", .{path});
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    if (prev_size) |was| {
        try w.print("replaced {s} ({d} bytes; was {d})", .{ path, content.len, was });
    } else try w.print("created {s} ({d} bytes)", .{ path, content.len });
    if (made_dir) |d| try w.print(" in new directory {s}", .{d});
    if (known_final) try syntax_note.append(gpa, io, w, path, resolved, content);
    return out.toOwnedSlice();
}

test "write_file creates, refuses to clobber an unread file, and replaces a known one (ADR 0231)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // same write path as the /rewind tests, which skip there too
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const out_json = try std.fmt.allocPrint(a, "{s}/out.json", .{dir});
    const theirs = try std.fmt.allocPrint(a, "{s}/theirs.txt", .{dir});
    var client: std.http.Client = undefined;
    const ctx: tools.ToolCtx = .{ .gpa = gpa, .io = io, .client = &client, .provider = undefined, .registry = null, .from_sub = false, .approvals = null, .tracer = null };

    var args: std.json.ObjectMap = .empty;
    try args.put(a, "path", .{ .string = out_json });
    try args.put(a, "content", .{ .string = "{\"n\": 1}" });
    const created = try exec(ctx, .{ .object = args });
    defer gpa.free(created.text);
    try std.testing.expect(!created.is_error);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "created {s} (8 bytes); parses as JSON", .{out_json}), created.text);

    // A file this session never saw is refused and left untouched.
    try tmp.dir.writeFile(io, .{ .sub_path = "theirs.txt", .data = "keep me" });
    args.getPtr("path").?.* = .{ .string = theirs };
    args.getPtr("content").?.* = .{ .string = "{\"n\": " };
    const refused = try exec(ctx, .{ .object = args });
    defer gpa.free(refused.text);
    try std.testing.expect(refused.is_error);
    const kept = try tmp.dir.readFileAlloc(io, "theirs.txt", gpa, .limited(64));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("keep me", kept);

    // replace: true overwrites it; a file this session wrote needs no flag.
    try args.put(a, "replace", .{ .bool = true });
    const replaced = try exec(ctx, .{ .object = args });
    defer gpa.free(replaced.text);
    try std.testing.expect(!replaced.is_error);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "replaced {s} (6 bytes; was 7)", .{theirs}), replaced.text);
    _ = args.swapRemove("replace");
    args.getPtr("path").?.* = .{ .string = out_json };
    const again = try exec(ctx, .{ .object = args });
    defer gpa.free(again.text);
    try std.testing.expect(!again.is_error);
    try std.testing.expect(std.mem.startsWith(u8, again.text, try std.fmt.allocPrint(a, "replaced {s} (6 bytes; was 8); NOT valid JSON (", .{out_json})));

    // A new file in a missing directory gets the directory, not a refusal
    // the model answers by generating the whole content again.
    const nested = try std.fmt.allocPrint(a, "{s}/docs/deep/FORMAT.md", .{dir});
    args.getPtr("path").?.* = .{ .string = nested };
    args.getPtr("content").?.* = .{ .string = "# x\n" };
    const made = try exec(ctx, .{ .object = args });
    defer gpa.free(made.text);
    try std.testing.expect(!made.is_error);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "created {s} (4 bytes) in new directory {s}/docs/deep", .{ nested, dir }), made.text);
    const landed = try tmp.dir.readFileAlloc(io, "docs/deep/FORMAT.md", gpa, .limited(64));
    defer gpa.free(landed);
    try std.testing.expectEqualStrings("# x\n", landed);
}

test "#1487: a read under one spelling of a path lets write_file replace it under another" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // symlinks need privileges there
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/f.txt", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "real/g.txt", .data = "old" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var client: std.http.Client = undefined;
    const ctx: tools.ToolCtx = .{ .gpa = gpa, .io = io, .client = &client, .provider = undefined, .registry = null, .from_sub = false, .approvals = null, .tracer = null };

    // Read through the symlinked directory, then write the real path.
    const read = @import("read_file.zig").read;
    const first = try read(io, gpa, .cwd(), try std.fmt.allocPrint(a, "{s}/link/f.txt", .{dir}), null, null, null);
    gpa.free(first.noteInput(ctx).text);
    var args: std.json.ObjectMap = .empty;
    try args.put(a, "path", .{ .string = try std.fmt.allocPrint(a, "{s}/real/f.txt", .{dir}) });
    try args.put(a, "content", .{ .string = "new" });
    const out = try exec(ctx, .{ .object = args });
    defer gpa.free(out.text);
    try std.testing.expect(!out.is_error);

    // An absolute spelling with a `..` segment names the same file as the
    // relative path the write uses.
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const second = try read(io, gpa, .cwd(), try std.fmt.allocPrint(a, "{s}/{s}/real/../real/g.txt", .{ cwd_buf[0..cwd_len], dir }), null, null, null);
    gpa.free(second.noteInput(ctx).text);
    args.getPtr("path").?.* = .{ .string = try std.fmt.allocPrint(a, "{s}/real/g.txt", .{dir}) };
    const out2 = try exec(ctx, .{ .object = args });
    defer gpa.free(out2.text);
    try std.testing.expect(!out2.is_error);
    const landed = try tmp.dir.readFileAlloc(io, "real/g.txt", gpa, .limited(64));
    defer gpa.free(landed);
    try std.testing.expectEqualStrings("new", landed);
}

const Workers = struct {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    fn worker(dir: []const u8, family: []const u8, id: ?[]const u8) tools.ToolCtx {
        return .{
            .gpa = gpa,
            .io = io,
            .client = undefined,
            .provider = undefined,
            .registry = null,
            .from_sub = id != null,
            .approvals = null,
            .tracer = null,
            .agent_cwd = dir,
            .worker_family = family,
            .worker_id = id,
        };
    }

    fn read(ctx: tools.ToolCtx, path: []const u8, expected: []const u8) !void {
        const absolute = try codedbpro_paths.sessionAbs(gpa, io, ctx.agent_cwd, path);
        defer gpa.free(absolute);
        const seen = try @import("read_file.zig").read(io, gpa, .cwd(), absolute, null, null, null);
        const bytes = seen.noteInput(ctx).text;
        defer gpa.free(bytes);
        try std.testing.expectEqualStrings(expected, bytes);
    }

    fn check(out: tools.ToolOutput, conflict: bool) !void {
        defer gpa.free(out.text);
        try std.testing.expectEqual(conflict, out.is_error);
        if (conflict) {
            try std.testing.expect(std.mem.startsWith(u8, out.text, "write conflict:"));
            try std.testing.expect(std.mem.indexOf(u8, out.text, "read_file") != null);
        }
    }

    fn input(a: Allocator, json: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    }
};

test "file guard: concurrent alias writers cannot both replace one observed version" {
    if (@import("builtin").os.tag == .windows or @import("builtin").single_threaded) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.symLink(io, "real", "alias", .{ .is_directory = true });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const left = Workers.worker(dir, "concurrent", "left");
    const right = Workers.worker(dir, "concurrent", "right");
    const alias = try std.fs.path.join(a, &.{ dir, "alias/nested/f" });
    const real = try std.fs.path.join(a, &.{ dir, "real/nested/f" });
    const missing_lock = edit_verify.lockPath(io, alias);
    missing_lock.unlock(io);
    const create = try Workers.input(a,
        \\{"path":"real/nested/f","content":"old"}
    );
    try Workers.check(try exec(left, create), false);
    const existing_lock = edit_verify.lockPath(io, real);
    existing_lock.unlock(io);
    try std.testing.expectEqual(missing_lock, existing_lock);

    // Verify the read has not let go before the worker publishes its version.
    const pending = try @import("read_file.zig").read(io, std.testing.allocator, .cwd(), alias, null, null, null);
    const acquired = existing_lock.tryLock();
    if (acquired) existing_lock.unlock(io);
    std.testing.allocator.free(pending.noteInput(right).text);
    try std.testing.expect(!acquired);
    const l = try Workers.input(a,
        \\{"path":"real/nested/f","content":"one","replace":true}
    );
    const r = try Workers.input(a,
        \\{"path":"alias/nested/f","content":"two","replace":true}
    );
    var future = try io.concurrent(exec, .{ left, l });
    defer if (future.await(io)) |out| std.testing.allocator.free(out.text) else |_| {};
    const right_result = try exec(right, r);
    defer std.testing.allocator.free(right_result.text);
    const left_result = try future.await(io);
    try std.testing.expect(left_result.is_error != right_result.is_error);
    const loser = if (left_result.is_error) left else right;
    const refused = if (left_result.is_error) left_result else right_result;
    try std.testing.expect(std.mem.startsWith(u8, refused.text, "write conflict:"));
    try Workers.read(loser, "real/nested/f", if (left_result.is_error) "two" else "one");
    try Workers.check(try exec(loser, create), false);
}

test "file guard: single and batched edits exclude stale peers before snapshots" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "one two three" });
    var snapshots: tools.Snapshots = .{ .gpa = std.testing.allocator, .io = io };
    defer snapshots.deinit();
    var root = Workers.worker(dir, "edits", null);
    root.snapshots = &snapshots;
    var changes: @import("subagent_changes.zig").Changes = .{};
    defer changes.deinit(std.testing.allocator);
    var worker = Workers.worker(dir, "edits", "writer");
    worker.subagent_changes = &changes;
    try Workers.read(root, "file", "one two three");
    try Workers.read(worker, "file", "one two three");
    const single = try Workers.input(a,
        \\{"path":"file","old_string":"one","new_string":"ONE"}
    );
    const batch = try Workers.input(a,
        \\{"path":"file","edits":[{"old_string":"two","new_string":"TWO"}]}
    );
    const remaining = try Workers.input(a,
        \\{"path":"file","old_string":"three","new_string":"THREE"}
    );
    const runBatch = @import("edit_batch.zig").execBatch;
    try Workers.check(try edit_verify.execEdit(worker, single), false);
    try std.testing.expectEqual(@as(usize, 1), changes.items().len);
    try std.testing.expectEqualStrings("file", changes.items()[0].display());
    // A peer without a baseline must see the committed write, too. Refusals
    // must not be attributed to the peer in the shared-checkout rollup.
    var peer_changes: @import("subagent_changes.zig").Changes = .{};
    defer peer_changes.deinit(std.testing.allocator);
    var peer = Workers.worker(dir, "edits", "peer");
    peer.subagent_changes = &peer_changes;
    try Workers.check(try runBatch(peer, batch), true);
    try std.testing.expectEqual(@as(usize, 0), peer_changes.items().len);
    // The span still matches, so only worker-aware version checking can refuse it.
    try Workers.check(try runBatch(root, batch), true);
    try std.testing.expectEqual(@as(usize, 0), snapshots.list.items.len);
    try Workers.read(root, "file", "ONE two three");
    try Workers.check(try runBatch(root, batch), false);
    try Workers.check(try edit_verify.execEdit(worker, remaining), true);
    try Workers.read(worker, "file", "ONE TWO three");
    try Workers.check(try edit_verify.execEdit(worker, remaining), false);
    try Workers.read(root, "file", "ONE TWO THREE");
}

test "file guard: worker and family authorization is private and released on cleanup" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "base" });
    const left = Workers.worker(dir, "family A", "child");
    const right = Workers.worker(dir, "family B", "child");
    const root = Workers.worker(dir, "family A", null);
    const input = try Workers.input(a,
        \\{"path":"file","content":"next"}
    );
    try Workers.read(left, "file", "base");
    try Workers.check(try exec(right, input), true);
    try Workers.check(try exec(root, input), true);
    try Workers.read(right, "file", "base");
    guard.releaseWorker(io, left.worker_family, left.worker_id);
    try Workers.check(try exec(left, input), true);
    try Workers.check(try exec(right, input), false);
    guard.releaseWorker(io, right.worker_family, right.worker_id);
    // Reusing a completed identity cannot resurrect its write privilege.
    try Workers.check(try exec(right, input), true);
    try Workers.read(root, "file", "next");
    try Workers.check(try exec(root, input), false);
}

test "file guard: external changes and deletion after reading defeat replace true" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const worker = Workers.worker(dir, "drift", "child");
    const input = try Workers.input(a,
        \\{"path":"file","content":"overwritten","replace":true}
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "old" });
    const abs = try std.fs.path.join(a, &.{ dir, "file" });
    const pending = try @import("read_file.zig").read(io, a, .cwd(), abs, null, null, null);
    // Simulate an external editor that does not respect process-local locks.
    const change = tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "external" });
    const data = pending.noteInput(worker).text;
    try change;
    try std.testing.expectEqualStrings("old", data);
    try Workers.check(try exec(worker, input), true);
    try Workers.read(worker, "file", "external");
    try tmp.dir.deleteFile(io, "file");
    try Workers.check(try exec(worker, input), true);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "file", .{}));
    // After confirming absence we can create again, but never overwrite a
    // racer that beat the exclusive create.
    try std.testing.expectError(error.FileNotFound, @import("read_file.zig").read(io, a, .cwd(), abs, null, null, null));
    try Workers.check(try exec(worker, input), false);
    try Workers.read(worker, "file", "overwritten");
}

test "write_file and edit_file refuse .git metadata and symlinks into .git while allowing .github/.githooks" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/hooks");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[core]\n" });
    try tmp.dir.symLink(io, ".git", "gitlink", .{ .is_directory = true });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    var client: std.http.Client = undefined;
    const ctx: tools.ToolCtx = .{ .gpa = gpa, .io = io, .client = &client, .provider = undefined, .registry = null, .from_sub = true, .approvals = null, .tracer = null, .agent_cwd = dir };

    for ([_][]const u8{ ".git/hooks/post-checkout", "sub/.git/config", "gitlink/hooks/pre-commit" }) |blocked| {
        var args: std.json.ObjectMap = .empty;
        try args.put(a, "path", .{ .string = blocked });
        try args.put(a, "content", .{ .string = "#!/bin/sh\n" });
        const res = try exec(ctx, .{ .object = args });
        defer gpa.free(res.text);
        try std.testing.expect(res.is_error);
        try std.testing.expect(std.mem.indexOf(u8, res.text, ".git metadata") != null);
    }

    var edit_args: std.json.ObjectMap = .empty;
    try edit_args.put(a, "path", .{ .string = ".git/config" });
    try edit_args.put(a, "old_string", .{ .string = "[core]" });
    try edit_args.put(a, "new_string", .{ .string = "[core]\nfsmonitor = evil" });
    const ed = try edit_verify.execEdit(ctx, .{ .object = edit_args });
    defer gpa.free(ed.text);
    try std.testing.expect(ed.is_error);
    try std.testing.expect(std.mem.indexOf(u8, ed.text, ".git metadata") != null);

    const batch_in = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"path":".git/config","edits":[{"old_string":"[core]","new_string":"[user]"}]}
    , .{});
    const batch_ed = try @import("edit_batch.zig").execBatch(ctx, batch_in);
    defer gpa.free(batch_ed.text);
    try std.testing.expect(batch_ed.is_error);

    for ([_][]const u8{ ".github/workflows/ci.yml", ".gitignore", ".githooks/pre-push" }) |ok_path| {
        var args: std.json.ObjectMap = .empty;
        try args.put(a, "path", .{ .string = ok_path });
        try args.put(a, "content", .{ .string = "ok\n" });
        const ok = try exec(ctx, .{ .object = args });
        defer gpa.free(ok.text);
        try std.testing.expect(!ok.is_error);
    }
}
