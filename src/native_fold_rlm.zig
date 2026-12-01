//! Catalog tests for default `rlm` (ADR 0140). Split out of native_fold.zig
//! so that file stays under the 600-line ceiling.

const std = @import("std");
const fold = @import("native_fold.zig");
const schema_mod = @import("schema.zig");
const rlm = @import("rlm.zig");
const rlm_spec = @import("rlm_spec.zig");
const mcp_schema_gate = @import("mcp_schema_gate.zig");
const no_local = @import("no_local_tools.zig");

fn isolate() void {
    fold.enabled = true;
    fold.resetRlmDiscovery();
    fold.resetContextKnob();
}

test "rlm joins the fold only while available (off under --old)" {
    const saved_avail = rlm_spec.available.load(.monotonic);
    const saved_enabled = fold.enabled;
    defer {
        rlm_spec.available.store(saved_avail, .monotonic);
        fold.enabled = saved_enabled;
        fold.resetRlmDiscovery();
    }
    isolate();
    rlm_spec.available.store(false, .monotonic);
    try std.testing.expect(!fold.isFolded("rlm"));
    try std.testing.expect(!fold.blocked("rlm"));
    try std.testing.expect(!fold.listed());

    rlm_spec.available.store(true, .monotonic);
    try std.testing.expect(fold.isFolded("rlm"));
    try std.testing.expect(fold.listed());
    try std.testing.expect(fold.blocked("rlm"));
    fold.markLoaded("rlm");
    try std.testing.expect(fold.isLoaded("rlm"));
    try std.testing.expect(!fold.blocked("rlm"));
}

test "folded rlm stays off the catalog when rlm is off; on lists it" {
    const saved_avail = rlm.available;
    const saved_spec = rlm_spec.available.load(.monotonic);
    const saved_enabled = fold.enabled;
    defer {
        rlm.available = saved_avail;
        rlm_spec.available.store(saved_spec, .monotonic);
        rlm.sync();
        fold.enabled = saved_enabled;
        fold.resetRlmDiscovery();
    }
    isolate();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const meta = [_]schema_mod.ToolSpec{.{
        .name = mcp_schema_gate.tool_name,
        .desc = mcp_schema_gate.tool_desc,
        .schema = mcp_schema_gate.tool_schema,
    }};
    const with_rlm = [_]schema_mod.ToolSpec{
        meta[0],
        .{ .name = rlm.tool_name, .desc = rlm.tool_desc, .schema = rlm.tool_schema },
    };

    rlm.available = false;
    rlm.sync();
    const off = try schema_mod.renderRootTools(arena, .openai, &meta, &.{});
    try std.testing.expect(std.mem.indexOf(u8, off, "rlm") == null);

    rlm.available = true;
    rlm.sync();
    try std.testing.expect(fold.isFolded("rlm"));
    try std.testing.expect(fold.listed());
    try std.testing.expect(!fold.catalogSkips("rlm"));
    const shown = try schema_mod.renderRootTools(arena, .openai, &with_rlm, &.{});
    try std.testing.expect(std.mem.indexOf(u8, shown, "rlm") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "llm_query") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, rlm.tool_schema) != null);
}

test "lean still lists rlm when it is available" {
    const saved_avail = rlm.available;
    const saved_spec = rlm_spec.available.load(.monotonic);
    const saved_enabled = fold.enabled;
    const saved_lean = no_local.lean;
    defer {
        rlm.available = saved_avail;
        rlm_spec.available.store(saved_spec, .monotonic);
        rlm.sync();
        fold.enabled = saved_enabled;
        no_local.lean = saved_lean;
        fold.resetRlmDiscovery();
    }
    isolate();
    no_local.lean = true;
    rlm.available = true;
    rlm.sync();
    try std.testing.expect(fold.isFolded("rlm"));
    try std.testing.expect(fold.listed());
    try std.testing.expect(!fold.catalogSkips("rlm"));

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const specs = [_]schema_mod.ToolSpec{
        .{ .name = rlm.tool_name, .desc = rlm.tool_desc, .schema = rlm.tool_schema },
    };
    const shown = try schema_mod.renderRootTools(arena, .openai, &specs, &.{});
    try std.testing.expect(std.mem.indexOf(u8, shown, "llm_query") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, rlm.tool_schema) != null);
}

test "a four-wide native batch is not required to list rlm" {
    const saved_spec = rlm_spec.available.load(.monotonic);
    defer {
        rlm_spec.available.store(saved_spec, .monotonic);
        fold.resetRlmDiscovery();
    }
    isolate();
    rlm_spec.available.store(true, .monotonic);
    try std.testing.expect(fold.listed());
    try std.testing.expect(!fold.noticeWideNative(&.{ "read_file", "codedb", "bash" }));
    try std.testing.expect(!fold.noticeWideNative(&.{ "read_file", "codedb", "bash", "webfetch" }));
    try std.testing.expect(fold.listed());
}

test "MCP fan-out does not hide an available rlm" {
    const saved_spec = rlm_spec.available.load(.monotonic);
    defer {
        rlm_spec.available.store(saved_spec, .monotonic);
        fold.resetRlmDiscovery();
    }
    isolate();
    rlm_spec.available.store(true, .monotonic);
    try std.testing.expect(fold.listed());
    try std.testing.expect(!fold.noticeWideNative(&.{
        "mcp__linear__list_comments",
        "mcp__linear__list_comments",
        "mcp__linear__list_comments",
        "mcp__linear__list_comments",
    }));
    try std.testing.expect(fold.listed());
}

test "crossing 50% of compactAt does not change listing" {
    const saved_spec = rlm_spec.available.load(.monotonic);
    defer {
        rlm_spec.available.store(saved_spec, .monotonic);
        fold.resetRlmDiscovery();
        fold.resetContextKnob();
    }
    isolate();
    rlm_spec.available.store(true, .monotonic);
    try std.testing.expect(fold.listed());
    try std.testing.expect(!fold.noticeContext(0, 8000));
    try std.testing.expect(!fold.noticeContext(4000, 8000));
    try std.testing.expect(fold.listed());
}

test "available rlm stays in the catalog head without a late tail append" {
    const saved_avail = rlm.available;
    const saved_spec = rlm_spec.available.load(.monotonic);
    const saved_stable = mcp_schema_gate.g_stable_catalog;
    defer {
        rlm.available = saved_avail;
        rlm_spec.available.store(saved_spec, .monotonic);
        rlm.sync();
        mcp_schema_gate.g_stable_catalog = saved_stable;
        fold.resetRlmDiscovery();
        fold.resetContextKnob();
    }
    isolate();
    mcp_schema_gate.g_stable_catalog = true;
    rlm.available = true;
    rlm.sync();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const specs = [_]schema_mod.ToolSpec{
        .{
            .name = mcp_schema_gate.tool_name,
            .desc = mcp_schema_gate.tool_desc,
            .schema = mcp_schema_gate.tool_schema,
        },
        .{ .name = "bash", .desc = "run a command", .schema = "{\"type\":\"object\"}" },
        .{ .name = rlm.tool_name, .desc = rlm.tool_desc, .schema = rlm.tool_schema },
    };

    const first = try schema_mod.renderRootTools(arena, .openai, &specs, &.{});
    try std.testing.expect(std.mem.indexOf(u8, first, "rlm") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, rlm.tool_schema) != null);
    try std.testing.expect(!fold.noticeContext(50_000, 80_000));
    const again = try schema_mod.renderRootTools(arena, .openai, &specs, &.{});
    try std.testing.expectEqualStrings(first, again);
}

test "explicit rlm wording is not required to list rlm" {
    const saved_avail = rlm.available;
    defer {
        rlm.available = saved_avail;
        rlm.sync();
        fold.resetRlmDiscovery();
    }
    isolate();
    rlm.available = true;
    rlm.sync();
    try std.testing.expect(fold.listed());
    try std.testing.expect(!fold.noticeExplicit("summarize the architecture"));
    try std.testing.expect(fold.listed());
}
