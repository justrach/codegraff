//! Cache-friendly skill catalog deltas plus opt-in compact skill display modes.
//!
//! Startup pins `skill_docs.g_skills` into the system-prompt prefix. When a
//! SKILL.md is added, edited, or removed (or `/skills add|remove` runs) mid-
//! session, `deliver` emits a compact `<context key="core/skills_delta">` notice
//! right before the pending prompt without rewriting the cached prefix or
//! mutating `skill_docs.g_skills`. Compaction resets the delta byte budget and
//! folds the live skill inventory into the fresh prefix.
//!
//! Companion toggles:
//! - `omit_descriptions` (`GRAFF_OMIT_SKILL_DESCRIPTIONS=1`, settings
//!   `"omit_skill_descriptions": true`): advertise skill names + source only.
//! - `pathless_host` (`GRAFF_PATHLESS_HOST_SKILLS=1`, settings
//!   `"pathless_host_skills": true`): hide filesystem paths for host (personal,
//!   plugin, builtin) skills across catalogs, deltas, and `skill` load footers.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const skill_docs = @import("skill_docs.zig");
const hot_context = @import("hot_context.zig");

pub const key = "core/skills_delta";

pub var deltas_enabled: bool = true;
pub var deltas_env_set: bool = false;
pub var omit_descriptions: bool = false;
pub var omit_env_set: bool = false;
pub var pathless_host: bool = false;
pub var pathless_env_set: bool = false;
pub var max_cumulative_bytes: usize = 4096;

const SkillSnap = struct {
    name: []u8,
    source: skill_docs.Source,
    desc_hash: u64,
};

const State = struct {
    armed: bool = false,
    lean: bool = false,
    home: []u8 = &.{},
    baked_section: []u8 = &.{},
    dir_sig: u64 = 0,
    seen_manual_gen: u32 = 0,
    cumulative_bytes: usize = 0,
    budget_noted: bool = false,
    believed: std.ArrayList(SkillSnap) = .empty,
};

const g_alloc = std.heap.page_allocator;
var g_lock: std.atomic.Value(bool) = .init(false);
var g_manual_gen: std.atomic.Value(u32) = .init(0);
var g: State = .{};

fn acquire() void {
    while (g_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn release() void {
    g_lock.store(false, .release);
}

fn parseBool(raw: []const u8) ?bool {
    const t = std.mem.trim(u8, raw, " \t");
    if (std.mem.eql(u8, t, "1") or std.ascii.eqlIgnoreCase(t, "true") or std.ascii.eqlIgnoreCase(t, "on") or std.ascii.eqlIgnoreCase(t, "yes")) return true;
    if (std.mem.eql(u8, t, "0") or std.ascii.eqlIgnoreCase(t, "false") or std.ascii.eqlIgnoreCase(t, "off") or std.ascii.eqlIgnoreCase(t, "no")) return false;
    return null;
}

pub fn applyEnv(raw_deltas: ?[]const u8, raw_omit: ?[]const u8, raw_pathless: ?[]const u8) void {
    if (raw_deltas) |v| if (parseBool(v)) |b| {
        deltas_env_set = true;
        deltas_enabled = b;
    };
    if (raw_omit) |v| if (parseBool(v)) |b| {
        omit_env_set = true;
        omit_descriptions = b;
    };
    if (raw_pathless) |v| if (parseBool(v)) |b| {
        pathless_env_set = true;
        pathless_host = b;
    };
}

pub fn loadSettings(io: Io, arena: Allocator) void {
    loadSettingsFrom(io, Io.Dir.cwd(), arena);
}

pub fn loadSettingsFrom(io: Io, dir: Io.Dir, arena: Allocator) void {
    const data = dir.readFileAlloc(io, ".harness/settings.json", arena, .limited(64 * 1024)) catch return;
    const parsed = std.json.parseFromSliceLeaky(Value, arena, data, .{}) catch return;
    if (parsed != .object) return;
    if (!deltas_env_set) if (parsed.object.get("skill_catalog_deltas")) |v| if (v == .bool) {
        deltas_enabled = v.bool;
    };
    if (!omit_env_set) if (parsed.object.get("omit_skill_descriptions")) |v| if (v == .bool) {
        omit_descriptions = v.bool;
    };
    if (!pathless_env_set) if (parsed.object.get("pathless_host_skills")) |v| if (v == .bool) {
        pathless_host = v.bool;
    };
}

pub fn noteManualChange() void {
    _ = g_manual_gen.fetchAdd(1, .release);
}

fn freeBelieved(list: *std.ArrayList(SkillSnap)) void {
    for (list.items) |s| g_alloc.free(s.name);
    list.clearRetainingCapacity();
}

fn clearLocked() void {
    g.armed = false;
    g.lean = false;
    if (g.home.len > 0) {
        g_alloc.free(g.home);
        g.home = &.{};
    }
    if (g.baked_section.len > 0) {
        g_alloc.free(g.baked_section);
        g.baked_section = &.{};
    }
    g.dir_sig = 0;
    g.seen_manual_gen = g_manual_gen.load(.acquire);
    g.cumulative_bytes = 0;
    g.budget_noted = false;
    freeBelieved(&g.believed);
}

pub fn reset() void {
    acquire();
    defer release();
    clearLocked();
}

pub fn resetForTest() void {
    reset();
    deltas_enabled = true;
    deltas_env_set = false;
    omit_descriptions = false;
    omit_env_set = false;
    pathless_host = false;
    pathless_env_set = false;
    max_cumulative_bytes = 4096;
}

const project_dirs = [_][]const u8{ ".claude/skills", ".grok/skills", ".codex/skills", ".agents/skills", ".cursor/skills", ".harness/skills" };
const personal_dirs = [_][]const u8{ ".claude/skills", ".codegraff/skills", ".harness/skills", ".grok/skills", ".codex/skills", ".agents/skills", ".cursor/skills-cursor", ".cursor/skills" };

fn statDirInto(io: Io, h: *std.hash.Wyhash, path: []const u8) void {
    h.update(path);
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch {
        h.update("-");
        return;
    };
    defer dir.close(io);
    const dst = dir.stat(io) catch {
        h.update("?");
        return;
    };
    const dm: i128 = dst.mtime.nanoseconds;
    h.update(std.mem.asBytes(&dm));
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        h.update(entry.name);
        if (entry.kind == .file) {
            if (dir.statFile(io, entry.name, .{})) |st| {
                const m: i128 = st.mtime.nanoseconds;
                h.update(std.mem.asBytes(&st.size));
                h.update(std.mem.asBytes(&m));
            } else |_| {}
        } else if (entry.kind == .directory or entry.kind == .sym_link) {
            var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
            const rel = std.fmt.bufPrint(&rel_buf, "{s}/SKILL.md", .{entry.name}) catch continue;
            if (dir.statFile(io, rel, .{})) |st| {
                const m: i128 = st.mtime.nanoseconds;
                h.update(std.mem.asBytes(&st.size));
                h.update(std.mem.asBytes(&m));
            } else |_| {}
        }
    }
}

fn dirSignature(io: Io, home: []const u8, lean: bool) u64 {
    var h = std.hash.Wyhash.init(0x736b69);
    for (project_dirs) |d| statDirInto(io, &h, d);
    if (!lean and home.len > 0) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        for (personal_dirs) |d| {
            const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ home, d }) catch continue;
            statDirInto(io, &h, p);
        }
    }
    return h.final();
}

fn fillBelieved(list: []const skill_docs.Skill, out: *std.ArrayList(SkillSnap)) void {
    freeBelieved(out);
    for (list) |sk| {
        const name = g_alloc.dupe(u8, sk.name) catch return;
        out.append(g_alloc, .{
            .name = name,
            .source = sk.source,
            .desc_hash = std.hash.Wyhash.hash(0x6465, sk.desc),
        }) catch {
            g_alloc.free(name);
            return;
        };
    }
}

/// Record the startup skill catalog baked into `sys_normal`.
pub fn noteBaked(io: Io, list: []const skill_docs.Skill, home: ?[]const u8, lean: bool, baked_section: []const u8) void {
    const h = home orelse "";
    const sig = dirSignature(io, h, lean);
    acquire();
    defer release();
    clearLocked();
    g.home = if (h.len > 0) g_alloc.dupe(u8, h) catch &.{} else &.{};
    g.baked_section = if (baked_section.len > 0) g_alloc.dupe(u8, baked_section) catch &.{} else &.{};
    g.lean = lean;
    g.dir_sig = sig;
    g.seen_manual_gen = g_manual_gen.load(.acquire);
    fillBelieved(list, &g.believed);
    g.armed = true;
}

fn findSnap(list: []const SkillSnap, name: []const u8) ?SkillSnap {
    for (list) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn findSkill(list: []const skill_docs.Skill, name: []const u8) ?skill_docs.Skill {
    for (list) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

/// Before a model request (`turn_inbox.deliver`): emit compact skill deltas
/// without mutating `skill_docs.g_skills` or rewriting the system prefix.
pub fn deliver(self: anytype) void {
    if (self.sub or !deltas_enabled) return;
    acquire();
    if (!g.armed) {
        release();
        return;
    }
    const lean = g.lean;
    const prev_sig = g.dir_sig;
    const prev_gen = g.seen_manual_gen;
    const home_copy = g_alloc.dupe(u8, g.home) catch {
        release();
        return;
    };
    release();
    defer g_alloc.free(home_copy);

    const now_gen = g_manual_gen.load(.acquire);
    const now_sig = dirSignature(self.io, home_copy, lean);
    if (now_sig == prev_sig and now_gen == prev_gen) return;

    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const current = skill_docs.scanCurrent(self.io, a, lean);

    var lines: Io.Writer.Allocating = .init(a);
    var any_delta = false;
    acquire();
    g.dir_sig = now_sig;
    g.seen_manual_gen = now_gen;
    for (current) |sk| {
        const dhash = std.hash.Wyhash.hash(0x6465, sk.desc);
        if (findSnap(g.believed.items, sk.name)) |old| {
            if (old.desc_hash == dhash and old.source == sk.source) continue;
            if (omit_descriptions)
                lines.writer.print("~ {s} ({s})\n", .{ sk.name, sk.source.label() }) catch {}
            else
                lines.writer.print("~ {s} ({s}): {s}\n", .{ sk.name, sk.source.label(), @import("util.zig").utf8Prefix(sk.desc, 160) }) catch {};
            any_delta = true;
        } else {
            if (omit_descriptions)
                lines.writer.print("+ {s} ({s})\n", .{ sk.name, sk.source.label() }) catch {}
            else
                lines.writer.print("+ {s} ({s}): {s}\n", .{ sk.name, sk.source.label(), @import("util.zig").utf8Prefix(sk.desc, 160) }) catch {};
            any_delta = true;
        }
    }
    for (g.believed.items) |old| {
        if (findSkill(current, old.name) != null) continue;
        lines.writer.print("- {s}\n", .{old.name}) catch {};
        any_delta = true;
    }
    fillBelieved(current, &g.believed);
    if (!any_delta) {
        release();
        return;
    }
    const raw = lines.writer.buffered();
    const over_budget = g.cumulative_bytes + raw.len > max_cumulative_bytes;
    const emit_budget_note = over_budget and !g.budget_noted;
    if (over_budget) {
        g.budget_noted = true;
    } else {
        g.cumulative_bytes += raw.len;
    }
    release();

    const body = if (over_budget) blk: {
        if (!emit_budget_note) return;
        break :blk a.dupe(u8, "<context key=\"core/skills_delta\">\nSkill catalog changed (delta budget reached; call `skill` with no name to list current skills).\n</context>") catch return;
    } else std.fmt.allocPrint(a, "<context key=\"{s}\">\nSkills changed mid-session:\n{s}</context>", .{ key, raw }) catch return;

    const msg = hot_context.retyped(self.arena, self.provider.kind, body) catch return;
    const items = self.messages.items;
    if (items.len > 0 and @import("messages.zig").userPromptText(items[items.len - 1]) != null and
        !@import("session_wake.zig").isNotice(items[items.len - 1]))
    {
        self.messages.insert(items.len - 1, msg) catch return;
    } else {
        self.messages.append(msg) catch return;
    }
    @import("prompt_cache_hud.zig").noteHot(key);
    @import("engine_sink.zig").forAgent(self).emit(self.io, .{ .session_notice = .{ .text = key, .tone = .dim } });
}

/// Compaction resets the delta budget and folds the live skill catalog into
/// the fresh system prefix so subsequent turns stay compact.
pub fn afterCompact(self: anytype) void {
    if (self.sub) return;
    acquire();
    if (!g.armed) {
        release();
        return;
    }
    const lean = g.lean;
    const home_copy = g_alloc.dupe(u8, g.home) catch {
        release();
        return;
    };
    const old_baked = g_alloc.dupe(u8, g.baked_section) catch {
        g_alloc.free(home_copy);
        release();
        return;
    };
    g.cumulative_bytes = 0;
    g.budget_noted = false;
    release();
    defer g_alloc.free(home_copy);
    defer g_alloc.free(old_baked);

    if (self.sys_base.len == 0) return;
    const current = skill_docs.scanCurrent(self.io, self.arena, lean);
    skill_docs.g_skills = current;
    const new_cat = skill_docs.promptCatalog(self.arena, current);
    const sig = dirSignature(self.io, home_copy, lean);
    acquire();
    g.dir_sig = sig;
    g.seen_manual_gen = g_manual_gen.load(.acquire);
    fillBelieved(current, &g.believed);
    if (!std.mem.eql(u8, old_baked, new_cat)) {
        if (g.baked_section.len > 0) g_alloc.free(g.baked_section);
        g.baked_section = if (new_cat.len > 0) g_alloc.dupe(u8, new_cat) catch &.{} else &.{};
        release();
        const next_base = if (old_baked.len > 0 and std.mem.indexOf(u8, self.sys_base, old_baked) != null)
            std.mem.replaceOwned(u8, self.arena, self.sys_base, old_baked, new_cat) catch return
        else if (new_cat.len > 0)
            std.fmt.allocPrint(self.arena, "{s}\n\n{s}", .{ self.sys_base, new_cat }) catch return
        else
            return;
        @import("prompts.zig").setSystemPrompts(self, next_base, self.arena) catch return;
    } else {
        release();
    }
}
