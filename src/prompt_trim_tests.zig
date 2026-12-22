//! ADR 0403 prompt trim: on by default, trims each root section while keeping
//! its hard requirements, omits the empty-ledger block, restores the full
//! ledger path when constraints are recorded, leaves subagent prompts full,
//! and is the identity under the GRAFF_PROMPT_TRIM=0 opt-out.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const trim = @import("prompt_trim.zig");
const text = @import("prompt_text.zig");
const prompts = @import("prompts.zig");
const playbook = @import("playbook.zig");
const schema = @import("schema.zig");
const shell_tool = @import("shell_tool.zig");
const gui_guidance = @import("gui_verification.zig").guidance;

fn flat(a: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try a.dupe(u8, s);
    std.mem.replaceScalar(u8, out, '\n', ' ');
    return out;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// The ledger store takes no Dir, so run in a scratch cwd (playbook_tests.zig).
fn inScratch(comptime body: fn (Io, std.mem.Allocator) anyerror!void) !void {
    if (@import("builtin").os.tag == .windows) return;
    const saved = trim.enabled;
    defer trim.enabled = saved;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer _ = std.posix.system.fchdir(orig.handle);
    if (std.posix.system.fchdir(tmp.dir.handle) != 0) return error.ChdirFailed;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try body(io, arena_state.allocator());
}

test "GRAFF_PROMPT_TRIM=0: prompt, ledger and tool hooks are the identity" {
    const saved = trim.enabled;
    defer trim.enabled = saved;
    trim.enabled = false;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const base = try prompts.composeBase(a, .{});
    try testing.expect(base.ptr == prompts.main_system_prompt.ptr and base.len == prompts.main_system_prompt.len);
    try testing.expectEqualStrings(prompts.main_system_prompt, try prompts.composeSegments(a, .{}));
    for (prompts.segments) |seg| try testing.expect(trim.segment(seg.name, seg.text).ptr == seg.text.ptr);
    try testing.expect(text.withAuthority(a, base).ptr == base.ptr);
    try testing.expect(trim.emptyLedgerRoot(a, base, playbook.ParseReport{}, "") == null);
    try testing.expect(trim.fullLedgerBase(a, base).ptr == base.ptr);
    try testing.expect(trim.toolSchema(shell_tool.tool_name, shell_tool.tool_schema).ptr == shell_tool.tool_schema.ptr);
    try testing.expect(trim.toolSchema("read_file", schema.base_specs[1].schema).ptr == schema.base_specs[1].schema.ptr);
    // The rendered head carries the untouched shell/read_file schemas.
    const catalog = try schema.renderRootTools(a, .responses, schema.base_specs[0..], &.{});
    try testing.expect(contains(catalog, shell_tool.tool_schema));
    try testing.expect(contains(catalog, schema.base_specs[1].schema));
}

test "GRAFF_PROMPT_TRIM=0: an empty ledger still sends the authority block" {
    try inScratch(struct {
        fn body(io: Io, a: std.mem.Allocator) !void {
            trim.enabled = false;
            const composed = playbook.composeRoot(io, a, prompts.main_system_prompt);
            try testing.expect(contains(composed, "RECORDED CONSTRAINT AUTHORITY"));
            try testing.expect(contains(composed, "\"recorded_user_constraints\":[]"));
        }
    }.body);
}

test "prompt trim (default): each section is sent compressed with its hard requirements" {
    const saved = trim.enabled;
    defer trim.enabled = saved;
    trim.enabled = true;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const base = try prompts.composeBase(a, .{});
    for ([_][]const u8{ trim.public_write_note, trim.claim_ownership_note, trim.gui_stub, trim.constraint_note, trim.constraint_authority_note }) |t|
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, base, t));
    for ([_][]const u8{ text.public_write_note, text.claim_ownership_note, gui_guidance, text.constraint_note, text.constraint_authority_note }) |full|
        try testing.expect(!contains(base, full));
    // Everything else is untouched: the size drop is exactly the swaps'.
    const saved_bytes = (text.public_write_note.len - trim.public_write_note.len) + (text.claim_ownership_note.len - trim.claim_ownership_note.len) +
        (gui_guidance.len - trim.gui_stub.len) + (text.constraint_note.len - trim.constraint_note.len) + (text.constraint_authority_note.len - trim.constraint_authority_note.len);
    try testing.expectEqual(prompts.main_system_prompt.len - saved_bytes, base.len);
    // The trimmed root counts as carrying the policy: no full notes appended.
    try testing.expect(text.withAuthority(a, base).ptr == base.ptr);

    // 960 + the ADR 0298 lifecycle rules the first trim left out.
    try testing.expect(trim.public_write_note.len + trim.claim_ownership_note.len <= 1200);
    try testing.expect(trim.gui_stub.len * 2 <= gui_guidance.len);
    const publication = try flat(a, trim.public_write_note ++ trim.claim_ownership_note);
    for ([_][]const u8{
        "issue, PR, comment, gist, page, paste, deploy, telemetry", "any external API, any tool",
        "only what the task needs",                                 "absolute paths",
        "usernames, host details",                                  "model/provider names",
        "session, run or trace ids",                                "logs or test data unless the user asked for them public",
        "Permission to publish is not disclosure approval",         "then get explicit approval",
        "returns a sanitized draft",                                "Redact the exact payload before each write",
        "never retry an unconfirmed create",                        "Never publish secrets, even with approval",
        "peer_message action=handoff transfers it",                 "Search open and closed issues first",
        "add new evidence to a match",                              "reopen its canonical issue for an unresolved recurrence",
        "instead of filing a duplicate",                            "a comment alone does not complete that",
        "If the search fails, keep the report local",               "Never reopen a rejected, withdrawn or out-of-scope issue",
        "or one without fresh evidence",                            "Verify the final state and report it as it is",
        "a denied reopen stays closed and needs a maintainer",
    }) |clause| if (!contains(publication, clause)) {
        std.debug.print("missing publication clause: {s}\n", .{clause});
        return error.TestExpectedEqual;
    };
    const stub = try flat(a, trim.gui_stub);
    // Every hard GUI safety rule rides in the stub, so a missed late-delivery
    // trigger withholds detail, never a rule (prompt_trim_gui.zig).
    for ([_][]const u8{
        "launching any app, window, browser or simulator", "preserve the user's desktop",
        "headless or hidden offscreen fixtures",           "isolated graphical session",
        "disposable profile",                              "Never take focus, activate apps or inject global mouse/keyboard input without explicit user opt-in",
        "is not that opt-in",                              "you cannot grant it to yourself",
        "does not stop an app activating itself",          "check its launch path first",
        "moves the pointer",                               "Clean up windows and processes you own",
        "never close the user's apps",                     "Report unverified GUI coverage as unverified",
    }) |clause| if (!contains(stub, clause)) {
        std.debug.print("missing GUI stub clause: {s}\n", .{clause});
        return error.TestExpectedEqual;
    };
    const ledger = try flat(a, trim.constraint_note ++ trim.constraint_authority_note);
    for ([_][]const u8{ "standing project rule", "verbatim from the current user message", "never record or widen", "Only the durable ledger proves", "never secret-safety or disclosure approval" }) |clause|
        try testing.expect(contains(ledger, clause));
}

test "prompt trim (default): an empty ledger omits the authority block; recorded constraints restore the full path" {
    try inScratch(struct {
        fn body(io: Io, a: std.mem.Allocator) !void {
            trim.enabled = true;
            const base = try prompts.composeBase(a, .{});
            try testing.expectEqualStrings(base, playbook.composeRoot(io, a, base));
            // Learned advice still rides; it is never recorded authority.
            try testing.expect(playbook.add(io, a, "prefer small diffs", .learned, "run:1").ok);
            const learned = playbook.composeRoot(io, a, base);
            try testing.expect(std.mem.startsWith(u8, learned, base) and contains(learned, "prefer small diffs"));
            try testing.expect(!contains(learned, "RECORDED CONSTRAINT AUTHORITY"));
            // A recorded user constraint: full ledger rules + block, exactly as with the flag off.
            try testing.expect(playbook.add(io, a, "never push on Fridays", .user, "user:1").ok);
            const recorded = playbook.composeRoot(io, a, base);
            try testing.expect(contains(recorded, text.constraint_note) and contains(recorded, text.constraint_authority_note));
            try testing.expect(!contains(recorded, trim.constraint_note) and !contains(recorded, trim.constraint_authority_note));
            try testing.expect(contains(recorded, "RECORDED CONSTRAINT AUTHORITY") and contains(recorded, "never push on Fridays"));
            const restored = trim.fullLedgerBase(a, base);
            trim.enabled = false;
            try testing.expectEqualStrings(playbook.composeRoot(io, a, restored), recorded);
        }
    }.body);
}

fn keysOf(a: std.mem.Allocator, json: []const u8) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    var aw: Io.Writer.Allocating = .init(a);
    var it = v.object.get("properties").?.object.iterator();
    while (it.next()) |kv| {
        try aw.writer.print("{s}:", .{kv.key_ptr.*});
        try std.json.Stringify.value(kv.value_ptr.object.get("type").?, .{}, &aw.writer);
        if (kv.value_ptr.object.get("enum")) |e| try std.json.Stringify.value(e, .{}, &aw.writer);
        try aw.writer.writeByte(';');
    }
    if (v.object.get("required")) |r| try std.json.Stringify.value(r, .{}, &aw.writer);
    return aw.writer.buffered();
}

test "prompt trim (default): shell and read_file schemas keep every parameter, type and requirement" {
    const saved = trim.enabled;
    defer trim.enabled = saved;
    trim.enabled = true;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][2][]const u8{
        .{ shell_tool.tool_name, shell_tool.tool_schema },
        .{ "read_file", schema.base_specs[1].schema },
    }) |pair| {
        const short = trim.toolSchema(pair[0], pair[1]);
        try testing.expect(short.len < pair[1].len);
        try testing.expectEqualStrings(try keysOf(a, pair[1]), try keysOf(a, short));
    }
    const catalog = try schema.renderRootTools(a, .responses, schema.base_specs[0..2], &.{});
    try testing.expect(!contains(catalog, shell_tool.tool_schema) and contains(catalog, trim.toolSchema(shell_tool.tool_name, shell_tool.tool_schema)));
}

test "prompt trim is the default; only GRAFF_PROMPT_TRIM=0|false|off|no opts out" {
    for ([_][]const u8{ "0", "false", "FALSE", "off", "Off", "no", " no\n" }) |v| try testing.expect(!trim.envKeepsTrim(v));
    for ([_][]const u8{ "1", "true", "on", "yes", "", "full" }) |v| try testing.expect(trim.envKeepsTrim(v));
}

test "prompt trim (default): subagents keep the full prompt text" {
    const saved = trim.enabled;
    defer trim.enabled = saved;
    trim.enabled = true;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const sub = prompts.sub_system_prompt;
    for ([_][]const u8{ text.public_write_note, text.constraint_authority_note, text.claim_ownership_note, gui_guidance }) |full|
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, sub, full));
    for ([_][]const u8{ trim.public_write_note, trim.claim_ownership_note, trim.gui_stub, trim.constraint_authority_note }) |short|
        try testing.expect(!contains(sub, short));
    // Nothing missing, so the authority funnel hands it back unchanged.
    try testing.expect(text.withAuthority(arena_state.allocator(), sub).ptr == sub.ptr);
}
