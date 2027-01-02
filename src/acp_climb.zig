//! ACP `graff/climb` (and `_codegraff/climb`) handler returning the same
//! canonical hill-climb run history, reproducer replay, and redacted export
//! preview payloads as `graff climb --json` (#2075).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const climb_cli = @import("climb_cli.zig");
const export_mod = @import("climb_export.zig");
const history = @import("climb_history.zig");
const proto = @import("acp_protocol.zig");
const types = @import("climb_types.zig");

fn strParam(params: ?std.json.Value, key: []const u8) []const u8 {
    const p = params orelse return "";
    if (p != .object) return "";
    const v = p.object.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn boolParam(params: ?std.json.Value, key: []const u8) bool {
    const p = params orelse return false;
    if (p != .object) return false;
    const v = p.object.get(key) orelse return false;
    return if (v == .bool) v.bool else false;
}

pub fn handle(arena: Allocator, io: Io, gpa: Allocator, out: *Io.Writer, req: proto.Request) !bool {
    if (!std.mem.eql(u8, req.method, "graff/climb") and !std.mem.eql(u8, req.method, "_codegraff/climb")) return false;
    if (req.id == null) return true;
    const repo_override = strParam(req.params, "repoRoot");
    const root = if (repo_override.len > 0) repo_override else try climb_cli.repoRoot(io, arena);
    const action = strParam(req.params, "action");
    if (std.mem.eql(u8, action, "list") or action.len == 0) {
        const ids = try history.listRunIds(io, arena, root);
        try proto.writeResult(out, req.id, .{ .runs = ids });
        return true;
    }
    const run_id = strParam(req.params, "runId");
    if (!types.safeId(run_id)) {
        try proto.writeError(out, req.id, proto.err_invalid_params, "graff/climb requires a valid runId");
        return true;
    }
    if (std.mem.eql(u8, action, "history")) {
        const view = types.loadRunView(io, arena, root, run_id) catch |err| {
            try proto.writeError(out, req.id, proto.err_invalid_params, @errorName(err));
            return true;
        };
        try proto.writeResult(out, req.id, view);
        return true;
    }
    if (std.mem.eql(u8, action, "export_preview")) {
        const preview = export_mod.buildPreview(io, arena, root, run_id, boolParam(req.params, "testOnly")) catch |err| {
            try proto.writeError(out, req.id, proto.err_invalid_params, @errorName(err));
            return true;
        };
        try proto.writeResult(out, req.id, preview);
        return true;
    }
    if (std.mem.eql(u8, action, "replay")) {
        var empty_env = std.process.Environ.Map.init(gpa);
        defer empty_env.deinit();
        const res = export_mod.replay(gpa, io, arena, root, run_id, &empty_env) catch |err| {
            try proto.writeError(out, req.id, proto.err_invalid_params, @errorName(err));
            return true;
        };
        try proto.writeResult(out, req.id, res);
        return true;
    }
    try proto.writeError(out, req.id, proto.err_invalid_params, "graff/climb action must be list, history, export_preview, or replay");
    return true;
}
