//! Private image snapshots and ACP `tool_call_update` image streaming.
//!
//! When a tool stages raster pixels into an Agent's `image_inbox.Sink`
//! (`read_file`, `python_repl` `view_image`, `web_qa`, or MCP image results),
//! `persistForCall` writes one immutable snapshot per image under
//! `$HOME/.graff/views/<32-hex>.<ext>` (0700 dir, 0600 file — the same private
//! trust boundary `html_view.zig` uses). Only the tiny metadata rows cross the
//! `--json` `tool_result` line, and `writeDoneWithImages` expands them into
//! both standard ACP v1 `image` content blocks and structured
//! `_meta["graff/images"]` entries so every ACP client can display them.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const proto = @import("acp_protocol.zig");
const image_inbox = @import("image_inbox.zig");
const PendingImage = @import("vision.zig").PendingImage;
const RunTaskMeta = @import("engine_events.zig").RunTaskMeta;
const ViewMeta = @import("acp_view_meta.zig").View;

pub const dir_name = ".graff/views";
/// Inline base64 ceiling per ACP `image` content block (1.5 MiB raw ≈ 2 MiB b64).
/// Larger snapshots still ride `_meta["graff/images"]` by local path.
pub const max_inline_raw_bytes: usize = 1536 * 1024;

pub const ToolImage = @import("engine_events.zig").ToolImageMeta;

pub fn extForMediaType(media_type: []const u8) []const u8 {
    if (std.mem.eql(u8, media_type, "image/jpeg") or std.mem.eql(u8, media_type, "image/jpg")) return ".jpg";
    if (std.mem.eql(u8, media_type, "image/webp")) return ".webp";
    if (std.mem.eql(u8, media_type, "image/gif")) return ".gif";
    return ".png";
}

/// True only for graff's own `<home>/.graff/views/<32-hex>.<png|jpg|webp|gif>`
/// snapshot path shape, matching `acp_view_meta.detect`'s strict validation.
pub fn isSafeViewImagePath(path: []const u8) bool {
    const marker = "/.graff/views/";
    const idx = std.mem.lastIndexOf(u8, path, marker) orelse return false;
    if (idx == 0) return false;
    const tail = path[idx + marker.len ..];
    const dot = std.mem.indexOfScalar(u8, tail, '.') orelse return false;
    if (dot != 32) return false;
    for (tail[0..32]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    const ext = tail[32..];
    return std.mem.eql(u8, ext, ".png") or std.mem.eql(u8, ext, ".jpg") or
        std.mem.eql(u8, ext, ".webp") or std.mem.eql(u8, ext, ".gif");
}

pub fn homeDir(registry: anytype) []const u8 {
    if (registry) |reg| if (reg.home.len > 0) return reg.home;
    if (@import("fleet.zig").g_home) |h| if (h.len > 0) return h;
    return @import("credential_store.zig").g_home;
}

pub fn writeSnapshot(io: Io, a: Allocator, home: []const u8, media_type: []const u8, raw_bytes: []const u8) !struct { id: []const u8, path: []const u8 } {
    if (home.len == 0 or raw_bytes.len == 0) return error.InvalidSnapshot;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const s = scratch.allocator();
    const dir = try std.fmt.allocPrint(s, "{s}/{s}", .{ home, dir_name });
    try Io.Dir.cwd().createDirPath(io, dir);
    if (builtin.os.tag != .windows)
        try Io.Dir.cwd().setFilePermissions(io, dir, @fromBackingInt(@intCast(0o700)), .{});
    var random: [16]u8 = undefined;
    io.random(&random);
    const id_hex = std.fmt.bytesToHex(random, .lower);
    const ext = extForMediaType(media_type);
    const path = try std.fmt.allocPrint(s, "{s}/{s}{s}", .{ dir, id_hex, ext });
    try @import("credential_store.zig").replaceFile(io, Io.Dir.cwd(), path, raw_bytes, @fromBackingInt(@intCast(0o600)));
    return .{
        .id = try a.dupe(u8, &id_hex),
        .path = try a.dupe(u8, path),
    };
}

/// Snapshot every image queued by batch call `seq` into `$HOME/.graff/views/`.
/// Allocation goes into `a` (typically the agent's history arena) so the
/// returned slice outlives the tool result emission without extra frees.
pub fn persistForCall(io: Io, gpa: Allocator, a: Allocator, home: []const u8, sink: *image_inbox.Sink, seq: u32) []const ToolImage {
    if (home.len == 0) return &.{};
    var buf: [image_inbox.cap]PendingImage = undefined;
    const staged = sink.snapshotForSeqLocked(io, seq, &buf);
    if (staged.len == 0) return &.{};
    var out: std.ArrayList(ToolImage) = .empty;
    const dec = std.base64.standard.Decoder;
    for (staged) |img| {
        if (img.b64.len == 0 or img.media_type.len == 0) continue;
        const raw_len = dec.calcSizeForSlice(img.b64) catch continue;
        if (raw_len == 0) continue;
        const raw = gpa.alloc(u8, raw_len) catch continue;
        defer gpa.free(raw);
        dec.decode(raw, img.b64) catch continue;
        const snap = writeSnapshot(io, a, home, img.media_type, raw) catch continue;
        out.append(a, .{
            .id = snap.id,
            .path = snap.path,
            .media_type = a.dupe(u8, img.media_type) catch continue,
            .label = a.dupe(u8, img.label) catch continue,
        }) catch continue;
    }
    return out.items;
}

fn strField(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

/// Parse the optional `images` array carried on a `--json` `tool_result` line.
/// Drops entries whose paths do not match graff's private views snapshot shape.
pub fn fromEvent(a: Allocator, ev: Value) []const ToolImage {
    if (ev != .object) return &.{};
    const arr = ev.object.get("images") orelse return &.{};
    if (arr != .array or arr.array.items.len == 0) return &.{};
    var out: std.ArrayList(ToolImage) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        const id = strField(item.object, "id") orelse continue;
        const path = strField(item.object, "path") orelse continue;
        const media_type = strField(item.object, "media_type") orelse continue;
        const label = strField(item.object, "label") orelse "";
        if (id.len != 32 or media_type.len == 0 or !isSafeViewImagePath(path)) continue;
        out.append(a, .{ .id = id, .path = path, .media_type = media_type, .label = label }) catch continue;
        if (out.items.len >= image_inbox.cap) break;
    }
    return out.items;
}

const AcpImageMeta = struct {
    id: []const u8,
    path: []const u8,
    mimeType: []const u8,
    label: []const u8,
};

const DoneWithImagesUpdate = struct {
    id: []const u8,
    status: []const u8,
    text: []const u8,
    view: ?ViewMeta,
    run_task: ?RunTaskMeta,
    images: []const ToolImage,
    io: ?Io,
    scratch: Allocator,

    pub fn jsonStringify(self: @This(), s: anytype) !void {
        try s.beginObject();
        try s.objectField("sessionUpdate");
        try s.write("tool_call_update");
        try s.objectField("toolCallId");
        try s.write(self.id);
        try s.objectField("status");
        try s.write(self.status);

        try s.objectField("content");
        try s.beginArray();
        if (self.text.len > 0) {
            try s.write(.{ .type = "content", .content = .{ .type = "text", .text = self.text } });
        }
        for (self.images) |img| {
            const b64 = readInlineBase64(self.io, self.scratch, img.path) orelse continue;
            const uri = std.fmt.allocPrint(self.scratch, "file://{s}", .{img.path}) catch "";
            try s.beginObject();
            try s.objectField("type");
            try s.write("content");
            try s.objectField("content");
            try s.beginObject();
            try s.objectField("type");
            try s.write("image");
            try s.objectField("mimeType");
            try s.write(img.media_type);
            try s.objectField("data");
            try s.write(b64);
            if (uri.len > 0) {
                try s.objectField("uri");
                try s.write(uri);
            }
            try s.endObject();
            try s.endObject();
        }
        try s.endArray();

        try s.objectField("_meta");
        try s.beginObject();
        if (self.view) |v| {
            try s.objectField("graff/view");
            try s.write(v);
        }
        if (self.run_task) |rt| {
            try s.objectField("codegraff/runTask");
            try s.write(rt);
        }
        try s.objectField("graff/images");
        try s.beginArray();
        for (self.images) |img| {
            try s.write(AcpImageMeta{
                .id = img.id,
                .path = img.path,
                .mimeType = img.media_type,
                .label = img.label,
            });
        }
        try s.endArray();
        try s.endObject();
        try s.endObject();
    }
};

fn readInlineBase64(maybe_io: ?Io, a: Allocator, path: []const u8) ?[]const u8 {
    const io = maybe_io orelse return null;
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_inline_raw_bytes)) catch return null;
    if (raw.len == 0) return null;
    const enc = std.base64.standard.Encoder;
    const b64 = a.alloc(u8, enc.calcSize(raw.len)) catch return null;
    _ = enc.encode(b64, raw);
    return b64;
}

pub fn writeDoneWithImages(
    w: *Io.Writer,
    session_id: []const u8,
    id: []const u8,
    status: []const u8,
    text: []const u8,
    view: ?ViewMeta,
    run_task: ?RunTaskMeta,
    images: []const ToolImage,
    io: ?Io,
) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    try proto.writeNotification(w, "session/update", .{
        .sessionId = session_id,
        .update = DoneWithImagesUpdate{
            .id = id,
            .status = status,
            .text = text,
            .view = view,
            .run_task = run_task,
            .images = images,
            .io = io,
            .scratch = arena.allocator(),
        },
    });
}

const testing = std.testing;
const tiny_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x00\x00\x00\x00\x3a\x7e\x9b\x55\x00\x00\x00\x0aIDATx\x9c\x63\x60\x00\x00\x00\x02\x00\x01\x48\xaf\xa4\x71\x00\x00\x00\x00IEND\xae\x42\x60\x82";

test "isSafeViewImagePath accepts only private 32-hex view snapshots" {
    const hex = "0123456789abcdef0123456789abcdef";
    try testing.expect(isSafeViewImagePath("/u/.graff/views/" ++ hex ++ ".png"));
    try testing.expect(isSafeViewImagePath("/u/.graff/views/" ++ hex ++ ".jpg"));
    try testing.expect(isSafeViewImagePath("/u/.graff/views/" ++ hex ++ ".webp"));
    try testing.expect(!isSafeViewImagePath("/etc/passwd"));
    try testing.expect(!isSafeViewImagePath("/u/.graff/views/" ++ hex ++ ".html"));
    try testing.expect(!isSafeViewImagePath("/u/.graff/views/short.png"));
    try testing.expect(!isSafeViewImagePath("/u/.graff/views/0123456789ABCDEF0123456789abcdef.png"));
}

test "persistForCall writes private snapshot without draining Sink and writeDoneWithImages streams ACP image + _meta" {
    const a = testing.allocator;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(home);

    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(tiny_png.len));
    defer a.free(b64);
    _ = enc.encode(b64, tiny_png);

    var sink: image_inbox.Sink = .{};
    try testing.expectEqual(image_inbox.Verdict.queued, sink.pushLocked(io, .{
        .media_type = "image/png",
        .b64 = b64,
        .label = "After: hero",
    }, 2));
    try testing.expectEqual(image_inbox.Verdict.queued, sink.pushLocked(io, .{
        .media_type = "image/png",
        .b64 = b64,
        .label = "Other call",
    }, 3));

    const persisted = persistForCall(io, a, arena.allocator(), home, &sink, 2);
    try testing.expectEqual(@as(usize, 1), persisted.len);
    try testing.expectEqualStrings("After: hero", persisted[0].label);
    try testing.expect(isSafeViewImagePath(persisted[0].path));
    // Non-destructive: model drain still sees both images.
    try testing.expect(!sink.isEmptyLocked(io));
    var drain_buf: [image_inbox.cap]PendingImage = undefined;
    try testing.expectEqual(@as(usize, 2), sink.drainLocked(io, true, &drain_buf).len);

    var out_buf: [8192]u8 = undefined;
    var w: Io.Writer = .fixed(&out_buf);
    try writeDoneWithImages(&w, "s1", "call-2", "completed", "[image attached]", null, null, persisted, io);
    const frame = w.buffered();
    try testing.expect(std.mem.indexOf(u8, frame, "\"type\":\"image\"") != null);
    try testing.expect(std.mem.indexOf(u8, frame, b64) != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\"graff/images\":[{\"id\":\"") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\"label\":\"After: hero\"") != null);
}
