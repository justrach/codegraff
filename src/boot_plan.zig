//! ADR 0381: the boot plan as data. Every phase graff runs between exec and
//! "ready for input", what state it reads and writes, which phases run
//! concurrently with the rest of boot, and per entry point the blocking list.
//!
//! `lean-proofs/Graff/BootPlan.lean` holds the same table and proves it safe
//! to optimise: reads come after their writers (and after concurrent writers
//! are joined), the blocking list is exactly what the entry point needs, and
//! no two live phases share written state. Both sides render the table to
//! `test_fixtures/boot_plan.txt`; the test below fails when this file and the
//! fixture disagree, and `scripts/eval-spec.sh --lean` when Lean and the
//! fixture do. `scripts/check-boot-plan.py` (tier 1) runs the binary and
//! requires its `GRAFF_BOOT_DEBUG` marks to be each entry's critical list.
//!
//! To change what blocks boot, edit `critical` here, in the Lean file, and in
//! the fixture, in one reviewed change.

const std = @import("std");

pub const Phase = enum {
    args,
    credentials,
    client,
    workspace,
    registry,
    settings,
    companion,
    approvals,
    prompt,
    root,
    session,
    history,
    cli_text,
    pre_auth,
    repl_loop,
    json_loop,
    acp_loop,
    first_request,
    ca_warm,
    catalog_fetch,
    companion_prewarm,
    update_refresh,
    repo_map_prewarm,

    pub fn row(p: Phase) Row {
        return rows[@backingInt(p)];
    }

    /// The `GRAFF_BOOT_DEBUG` label of a marked phase.
    pub fn label(p: Phase) []const u8 {
        return p.row().mark;
    }
};

pub const Res = enum { flags, keys, http, cwd, update_cache, mcp, settings, companion_slot, approvals, prompt, agent, session, history, ca_bundle, catalog_landing, terminal, repo_map };

pub const Kind = enum { critical, goal, joined, detached };

pub const Entry = enum { version, help, repl, json, acp, acp_pre_auth, oneshot };

pub const Row = struct {
    phase: Phase,
    kind: Kind,
    reads: []const Res = &.{},
    writes: []const Res = &.{},
    /// A concurrent phase starts when this phase ends.
    start: ?Phase = null,
    /// A joined phase is awaited when this phase begins.
    join: ?Phase = null,
    mark: []const u8 = "",
};

/// In `Phase` order, which is the boot-mark order.
pub const rows = [_]Row{
    .{ .phase = .args, .kind = .critical, .writes = &.{.flags}, .mark = "args" }, // args.zig
    .{ .phase = .credentials, .kind = .critical, .reads = &.{.flags}, .writes = &.{.keys}, .mark = "credentials/model" }, // startup_keys.zig
    .{ .phase = .client, .kind = .critical, .reads = &.{.flags}, .writes = &.{.http}, .mark = "CA warm scheduled" }, // http_client.Runtime
    .{ .phase = .workspace, .kind = .critical, .reads = &.{ .flags, .keys, .update_cache }, .writes = &.{ .cwd, .terminal }, .mark = "banner" }, // session_start.setupWorktreeAndBanner
    .{ .phase = .registry, .kind = .critical, .reads = &.{ .flags, .cwd }, .writes = &.{.mcp}, .mark = "MCP registry" }, // session_start.initRegistryConsent
    .{ .phase = .settings, .kind = .critical, .reads = &.{ .flags, .cwd }, .writes = &.{ .settings, .terminal }, .mark = "settings/theme" }, // session_settings.setupSkillsAndTheme
    .{ .phase = .companion, .kind = .critical, .reads = &.{ .settings, .companion_slot }, .writes = &.{.mcp}, .mark = "companion" }, // session_start.connectCompanion
    .{ .phase = .approvals, .kind = .critical, .reads = &.{ .flags, .cwd }, .writes = &.{.approvals}, .mark = "approvals/hooks/fleet" }, // session_run.initApprovalsHooksFleet
    .{ .phase = .prompt, .kind = .critical, .reads = &.{ .mcp, .settings, .cwd, .repo_map }, .writes = &.{.prompt}, .mark = "system prompt" }, // startup.buildSystemPrompt
    .{ .phase = .root, .kind = .critical, .reads = &.{ .prompt, .approvals, .mcp, .keys, .http, .cwd }, .writes = &.{.agent}, .mark = "root agent" }, // session_run.buildRootAgent
    .{ .phase = .session, .kind = .critical, .reads = &.{.agent}, .writes = &.{.session}, .mark = "session" }, // behaviour trace, save/resume, restore
    .{ .phase = .history, .kind = .critical, .writes = &.{.history}, .mark = "input history" }, // session_run.loadInputHistory: REPL edits it, --json rewrites it at exit
    .{ .phase = .cli_text, .kind = .goal, .reads = &.{.flags}, .writes = &.{.terminal} },
    .{ .phase = .pre_auth, .kind = .goal, .reads = &.{.keys}, .writes = &.{.terminal} },
    .{ .phase = .repl_loop, .kind = .goal, .reads = &.{ .agent, .session, .history } },
    .{ .phase = .json_loop, .kind = .goal, .reads = &.{ .agent, .session, .history } },
    .{ .phase = .acp_loop, .kind = .goal, .reads = &.{ .agent, .session } },
    .{ .phase = .first_request, .kind = .goal, .reads = &.{ .agent, .session, .ca_bundle } },
    .{ .phase = .ca_warm, .kind = .joined, .writes = &.{.ca_bundle}, .start = .client, .join = .first_request }, // awaited by the first TLS request
    .{ .phase = .catalog_fetch, .kind = .detached, .reads = &.{.keys}, .writes = &.{.catalog_landing}, .start = .credentials }, // ADR 0340
    .{ .phase = .companion_prewarm, .kind = .joined, .reads = &.{.flags}, .writes = &.{.companion_slot}, .start = .workspace, .join = .companion }, // ADR 0337/0339
    .{ .phase = .update_refresh, .kind = .detached, .writes = &.{.update_cache}, .start = .workspace }, // update_check_cache
    .{ .phase = .repo_map_prewarm, .kind = .joined, .reads = &.{ .flags, .cwd }, .writes = &.{.repo_map}, .start = .workspace, .join = .prompt }, // ADR 0427
};

comptime {
    for (rows, 0..) |r, i| std.debug.assert(@backingInt(r.phase) == i);
}

const session_critical = [_]Phase{ .args, .credentials, .client, .workspace, .registry, .settings, .companion, .approvals, .prompt, .root, .session };
const line_critical = session_critical ++ [_]Phase{.history};

/// The declared blocking work before each entry point is ready.
pub fn critical(e: Entry) []const Phase {
    return switch (e) {
        .version, .help => &.{.args},
        .acp_pre_auth => &.{ .args, .credentials },
        .repl, .json => &line_critical,
        .acp, .oneshot => &session_critical,
    };
}

pub fn concurrent(e: Entry) []const Phase {
    return switch (e) {
        .version, .help, .acp_pre_auth => &.{},
        .repl => &.{ .ca_warm, .catalog_fetch, .update_refresh, .repo_map_prewarm },
        .json, .acp => &.{ .ca_warm, .catalog_fetch, .repo_map_prewarm },
        .oneshot => &.{ .ca_warm, .catalog_fetch, .companion_prewarm, .repo_map_prewarm },
    };
}

pub fn goal(e: Entry) Phase {
    return switch (e) {
        .version, .help => .cli_text,
        .repl => .repl_loop,
        .json => .json_loop,
        .acp => .acp_loop,
        .acp_pre_auth => .pre_auth,
        .oneshot => .first_request,
    };
}

fn csv(w: *std.Io.Writer, items: anytype) !void {
    if (items.len == 0) return w.writeAll("-");
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll(@tagName(item));
    }
}

/// The fixture text, byte for byte what `Graff.BootPlan.table` prints.
pub fn render(w: *std.Io.Writer) !void {
    try w.writeAll("# boot plan: generated by lean-proofs/Graff/BootPlan.lean and src/boot_plan.zig\n");
    for (rows) |r| {
        try w.print("phase {t} {t} reads=", .{ r.phase, r.kind });
        try csv(w, r.reads);
        try w.writeAll(" writes=");
        try csv(w, r.writes);
        if (r.start) |p| try w.print(" start={t}", .{p});
        if (r.join) |p| try w.print(" join={t}", .{p});
        if (r.mark.len > 0) try w.print(" mark={s}", .{r.mark});
        try w.writeByte('\n');
    }
    for (std.enums.values(Entry)) |e| {
        try w.print("entry {t} goal={t} critical=", .{ e, goal(e) });
        try csv(w, critical(e));
        try w.writeAll(" concurrent=");
        try csv(w, concurrent(e));
        try w.writeByte('\n');
    }
}

test "ADR 0381: the boot plan matches the fixture the Lean model renders" {
    var buf: [8 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(&w);
    try std.testing.expectEqualStrings(@embedFile("test_fixtures/boot_plan.txt"), w.buffered());
}

test "ADR 0381: every critical phase is marked, in mark order" {
    for (std.enums.values(Entry)) |e| {
        var last: ?Phase = null;
        for (critical(e)) |p| {
            try std.testing.expectEqual(Kind.critical, p.row().kind);
            try std.testing.expect(p.label().len > 0);
            if (last) |l| try std.testing.expect(@backingInt(l) < @backingInt(p));
            last = p;
        }
    }
}
