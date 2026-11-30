//! Background jobs must not borrow the REPL turn's stack approval object or
//! provider strings. Session services remain borrowed until job teardown.
const std = @import("std");
const tools = @import("tools.zig");
const Provider = @import("provider.zig").Provider;
const Approvals = @import("approvals.zig").Approvals;

pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    history: ?std.heap.ArenaAllocator = null,
    approvals: Approvals = .{},

    pub fn init(gpa: std.mem.Allocator) Owned {
        return .{ .arena = .init(gpa) };
    }

    pub fn releaseHistory(self: *Owned) void {
        if (self.history) |*arena| arena.deinit();
        self.history = null;
    }

    pub fn deinit(self: *Owned) void {
        self.releaseHistory();
        self.arena.deinit();
    }

    pub fn provider(self: *Owned, source: Provider) !Provider {
        var copy = source;
        inline for (.{ "id", "url", "api_key", "model", "account" }) |field|
            @field(copy, field) = try self.arena.allocator().dupe(u8, @field(source, field));
        return copy;
    }

    pub fn context(self: *Owned, source: tools.ToolCtx) !tools.ToolCtx {
        const a = self.arena.allocator();
        var copy = source;
        copy.provider = try self.provider(source.provider);
        copy.lsp_registry = try @import("lsp_config.zig").clone(a, source.lsp_registry);
        copy.hard_policy = try @import("hard_policy_context.zig").clone(a, source.hard_policy orelse @import("hard_policy_context.zig").capture(source.io, a, source.agent_cwd, null));
        if (source.subagent_provider) |p| copy.subagent_provider = try self.provider(p);
        if (source.agent_cwd) |cwd| {
            copy.agent_cwd = try a.dupe(u8, cwd);
        } else {
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (std.process.currentPath(source.io, &cwd_buf)) |n| {
                copy.agent_cwd = try a.dupe(u8, cwd_buf[0..n]);
            } else |_| {}
        }
        copy.tools_used = null;
        copy.prepaid_handoff_wait = false; // applies only to the parent-side collect inside this launch
        copy.plan_read_owner = null;
        copy.worker_family = try a.dupe(u8, source.worker_family);
        copy.session_name = try a.dupe(u8, source.session_name);
        copy.parent_tool_call_id = try a.dupe(u8, source.parent_tool_call_id);
        copy.parent_task = try a.dupe(u8, source.parent_task);
        if (source.worker_handoff) |d| copy.worker_handoff = try d.clone(a);
        if (source.worker_read_files.len != 0) {
            const paths = try a.alloc([]const u8, source.worker_read_files.len);
            for (source.worker_read_files, paths) |path, *p| p.* = try a.dupe(u8, path);
            copy.worker_read_files = paths;
        }
        copy.parent_messages = &.{}; // the caller's history moves on once this call returns
        if (source.fork_source) |snapshot| {
            self.history = .init(source.gpa);
            copy.fork_source = try snapshot.clone(self.history.?.allocator());
        }
        if (source.worker_id) |id| copy.worker_id = try a.dupe(u8, id);
        if (source.approvals) |ap| {
            ap.mutex.lockUncancelable(source.io);
            defer ap.mutex.unlock(source.io);
            self.approvals.yolo = ap.yolo;
            for (ap.prefixes.items) |p| try self.approvals.prefixes.append(a, try a.dupe(u8, p));
            for (ap.plan_read_roots.items) |p| try self.approvals.plan_read_roots.append(a, try a.dupe(u8, p));
            copy.approvals = &self.approvals;
        }
        return copy;
    }
};
