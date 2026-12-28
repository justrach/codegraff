//! Tests for cache-friendly MCP catalog deltas (`catalog_deltas.zig`),
//! `additional_tools` re-announcements, and skill catalog deltas (`skill_deltas.zig`).

const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const Agent = @import("agent.zig").Agent;
const mcp = @import("mcp.zig");
const gate = @import("mcp_schema_gate.zig");
const catalog_deltas = @import("catalog_deltas.zig");
const skill_deltas = @import("skill_deltas.zig");
const skill_docs = @import("skill_docs.zig");
const hud = @import("prompt_cache_hud.zig");
const additional_tools = @import("additional_tools.zig");

fn makeTool(a: std.mem.Allocator, server: []const u8, name: []const u8, desc: []const u8, schema_json: []const u8) !mcp.Tool {
    return .{
        .server_index = 0,
        .server_name = server,
        .original_name = name,
        .qualified_name = try std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ server, name }),
        .description = desc,
        .input_schema = try std.json.parseFromSliceLeaky(Value, a, schema_json, .{}),
    };
}

fn rootAgent(a: std.mem.Allocator, reg: *mcp.Registry) Agent {
    return .{
        .gpa = std.testing.allocator,
        .arena = a,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = "anthropic", .kind = .anthropic, .auth = .x_api_key, .url = "", .api_key = "k", .model = "claude-sonnet-5-5", .context = 200_000 },
        .messages = std.json.Array.init(a),
        .sub = false,
        .label = "main",
        .out = null,
        .registry = reg,
        .sys_normal = "system",
        .sys_base = "system",
    };
}

test "catalog_deltas: live list_changed emits history delta, evicts loaded cache, keeps tools pinned" {
    gate.reset();
    defer gate.reset();
    catalog_deltas.reset();
    defer catalog_deltas.reset();
    hud.reset();
    defer hud.reset();
    const saved_sc = gate.g_stable_catalog;
    const saved_en = catalog_deltas.enabled;
    gate.g_stable_catalog = true;
    catalog_deltas.enabled = true;
    defer {
        gate.g_stable_catalog = saved_sc;
        catalog_deltas.enabled = saved_en;
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = mcp.Registry.empty(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    var srv: @import("mcp_rpc.zig").Server = .{ .name = "demo", .transport = .{ .dormant = .{ .cfg = .empty } } };
    var servers = [_]*@import("mcp_rpc.zig").Server{&srv};
    var initial = [_]mcp.Tool{try makeTool(a, "demo", "search", "v1 search", "{\"type\":\"object\"}")};
    @import("mcp_registry_state.zig").set(&reg, .{ .servers = &servers, .tools = &initial });

    var agent = rootAgent(a, &reg);
    try agent.messages.append(try @import("messages.zig").textMessage(a, "user", "hello"));
    try agent.ensureRootTools(.anthropic);
    const wire_tools_1 = try a.dupe(u8, agent.toolsJson());
    hud.noteRequest(std.testing.io, agent.sys_normal, wire_tools_1);
    catalog_deltas.pinAfterRequest(&agent);
    try std.testing.expect(catalog_deltas.isPinned());

    // Adding a deferred tool keeps the catalog pinned with zero busts.
    var added = [_]mcp.Tool{
        initial[0],
        try makeTool(a, "demo", "fetch", "fetch url", "{\"type\":\"object\"}"),
    };
    reg.setTools(&added);
    try std.testing.expectEqual(catalog_deltas.Action.keep_catalog, catalog_deltas.sync(&agent, true, false));
    try std.testing.expectEqualStrings(wire_tools_1, agent.toolsJson());

    // Load v1 so we prove evict() clears the cached schema on modify.
    const load1 = try gate.loadInto(a, &added, try std.json.parseFromSliceLeaky(Value, a, "{\"tools\":[\"mcp__demo__search\"]}", .{}));
    try std.testing.expectEqual(@as(usize, 1), load1.loaded);
    try std.testing.expect(gate.isLoaded("mcp__demo__search"));

    // Modify loaded search on Anthropic (non-additional_tools): evicts cache and requests tail rebuild.
    var updated = [_]mcp.Tool{
        try makeTool(a, "demo", "search", "v2 search", "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}"),
        added[1],
    };
    reg.setTools(&updated);
    const action = catalog_deltas.sync(&agent, true, false);
    try std.testing.expectEqual(catalog_deltas.Action.rebuild_tail, action);
    try std.testing.expect(!gate.isLoaded("mcp__demo__search"));
    const joined = try std.json.Stringify.valueAlloc(a, Value{ .array = agent.messages }, .{});
    try std.testing.expect(std.mem.indexOf(u8, joined, "mcp/catalog_delta") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "~ mcp__demo__search: v2 search") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "+ mcp__demo__fetch: fetch url") != null);
    const snap = hud.snapshot();
    try std.testing.expectEqual(@as(u32, 0), snap.busts);
    try std.testing.expect(snap.hot_updates >= 2);

    // Pinned listing stays frozen until compaction.
    const listing = try gate.descWithListing(a, &updated);
    try std.testing.expect(std.mem.indexOf(u8, listing, "demo (search);") != null);
    try std.testing.expect(std.mem.indexOf(u8, listing, "demo (search, fetch);") == null);

    // Compaction unpins and invalidates because the live catalog diverged.
    catalog_deltas.afterCompact(&agent);
    try std.testing.expect(!catalog_deltas.isPinned());
    try std.testing.expectEqual(@as(usize, 0), agent.tools_anthropic.len);
}

test "catalog_deltas: namespace withdrawal and unchanged restore emit terse notices" {
    gate.reset();
    defer gate.reset();
    catalog_deltas.reset();
    defer catalog_deltas.reset();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = mcp.Registry.empty(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    var srv: @import("mcp_rpc.zig").Server = .{ .name = "demo", .transport = .{ .dormant = .{ .cfg = .empty } } };
    var servers = [_]*@import("mcp_rpc.zig").Server{&srv};
    var initial = [_]mcp.Tool{try makeTool(a, "demo", "ping", "ping", "{\"type\":\"object\"}")};
    @import("mcp_registry_state.zig").set(&reg, .{ .servers = &servers, .tools = &initial });

    var agent = rootAgent(a, &reg);
    catalog_deltas.pinAfterRequest(&agent);
    var withdrawn = [_]@import("mcp_call.zig").Withdrawn{.{ .qualified_name = "mcp__demo__ping", .server = "demo", .reason = "connection closed" }};
    @import("mcp_registry_state.zig").set(&reg, .{ .servers = &servers, .tools = &.{}, .withdrawn = &withdrawn });
    try std.testing.expectEqual(catalog_deltas.Action.keep_catalog, catalog_deltas.sync(&agent, false, true));
    @import("mcp_registry_state.zig").set(&reg, .{ .servers = &servers, .tools = &initial, .withdrawn = &.{} });
    try std.testing.expectEqual(catalog_deltas.Action.keep_catalog, catalog_deltas.sync(&agent, true, false));
    const joined = try std.json.Stringify.valueAlloc(a, Value{ .array = agent.messages }, .{});
    try std.testing.expect(std.mem.indexOf(u8, joined, "Namespace withdrawn: demo (1 tool(s); connection closed)") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "Namespace restored: demo (unchanged, 1 tool(s))") != null);
}

test "additional_tools: re-announces modified tool definition after evict" {
    gate.reset();
    defer gate.reset();
    const saved_sc = gate.g_stable_catalog;
    gate.g_stable_catalog = true;
    defer gate.g_stable_catalog = saved_sc;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = mcp.Registry.empty(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    var srv: @import("mcp_rpc.zig").Server = .{ .name = "demo", .transport = .{ .dormant = .{ .cfg = .empty } } };
    var servers = [_]*@import("mcp_rpc.zig").Server{&srv};
    var v1 = [_]mcp.Tool{try makeTool(a, "demo", "run", "version one", "{\"type\":\"object\"}")};
    @import("mcp_registry_state.zig").set(&reg, .{ .servers = &servers, .tools = &v1 });

    var agent = rootAgent(a, &reg);
    agent.provider = .{ .id = "deepseek", .kind = .openai, .auth = .bearer, .url = "", .api_key = "k", .model = "deepseek-v4-flash", .context = 256_000 };
    _ = try gate.loadInto(a, &v1, try std.json.parseFromSliceLeaky(Value, a, "{\"tools\":[\"mcp__demo__run\"]}", .{}));
    additional_tools.sync(&agent);
    try std.testing.expectEqual(@as(usize, 1), agent.messages.items.len);
    additional_tools.sync(&agent);
    try std.testing.expectEqual(@as(usize, 1), agent.messages.items.len);

    // Replace tool description, evict & re-load: sync must re-announce v2.
    var v2 = [_]mcp.Tool{try makeTool(a, "demo", "run", "version two", "{\"type\":\"object\"}")};
    reg.setTools(&v2);
    try std.testing.expect(gate.evict("mcp__demo__run"));
    _ = try gate.loadInto(a, &v2, try std.json.parseFromSliceLeaky(Value, a, "{\"tools\":[\"mcp__demo__run\"]}", .{}));
    additional_tools.sync(&agent);
    try std.testing.expectEqual(@as(usize, 2), agent.messages.items.len);
    const second = agent.messages.items[1].object.get("content").?.string;
    try std.testing.expect(std.mem.indexOf(u8, second, "version two") != null);
}

test "skill_deltas: live add emits delta without rewriting g_skills, compaction folds, compact flags work" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    skill_deltas.resetForTest();
    defer skill_deltas.resetForTest();
    const prev_skills = skill_docs.g_skills;
    const prev_home = skill_docs.g_home;
    defer {
        skill_docs.g_skills = prev_skills;
        skill_docs.g_home = prev_home;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try Io.Dir.cwd().openDir(std.testing.io, ".", .{});
    defer orig.close(std.testing.io);
    defer _ = std.posix.system.fchdir(orig.handle);
    if (std.posix.system.fchdir(tmp.dir.handle) != 0) return error.ChdirFailed;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const initial = skill_docs.scanCurrent(io, a, true);
    skill_docs.g_skills = initial;
    const baked = skill_docs.promptCatalog(a, initial);
    skill_deltas.noteBaked(io, initial, "", true, baked);

    var reg = mcp.Registry.empty(std.testing.allocator, io);
    defer reg.deinit();
    var agent = rootAgent(a, &reg);
    agent.sys_base = "BASE";
    agent.sys_normal = "BASE";
    try agent.messages.append(try @import("messages.zig").textMessage(a, "user", "hi"));

    try Io.Dir.cwd().createDirPath(io, ".harness/skills/fresh");
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = ".harness/skills/fresh/SKILL.md",
        .data = "---\nname: fresh\ndescription: brand new playbook\n---\n\nDo the thing.\n",
    });
    skill_deltas.deliver(&agent);
    try std.testing.expectEqual(@as(usize, 0), skill_docs.g_skills.len);
    const joined = try std.json.Stringify.valueAlloc(a, Value{ .array = agent.messages }, .{});
    try std.testing.expect(std.mem.indexOf(u8, joined, "core/skills_delta") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "+ fresh (project): brand new playbook") != null);

    // Compaction folds the new skill into sys_base & g_skills.
    skill_deltas.afterCompact(&agent);
    try std.testing.expectEqual(@as(usize, 1), skill_docs.g_skills.len);
    try std.testing.expect(std.mem.indexOf(u8, agent.sys_normal, "fresh") != null);

    // omit_descriptions hides descriptions; pathless_host hides host dir/path footers.
    skill_deltas.omit_descriptions = true;
    const compact_cat = skill_docs.promptCatalog(a, &.{.{ .name = "demo", .desc = "secret desc", .body = "b", .source = .personal }});
    try std.testing.expect(std.mem.indexOf(u8, compact_cat, "demo (personal)") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact_cat, "secret desc") == null);

    skill_deltas.pathless_host = true;
    const rendered = try skill_docs.render(std.testing.allocator, io, .{ .name = "host", .desc = "d", .body = "hello", .dir = "/host/skills/host", .path = "/host/skills/host/SKILL.md", .source = .personal });
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "/host/skills") == null);
}

test "catalog_deltas: late first MCP join rebuilds when load_tool_schemas was absent" {
    gate.reset();
    defer gate.reset();
    catalog_deltas.reset();
    defer catalog_deltas.reset();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reg = mcp.Registry.empty(std.testing.allocator, std.testing.io);
    defer reg.deinit();
    var agent = rootAgent(a, &reg);
    agent.tools_anthropic = "[{\"name\":\"read_file\"}]";
    catalog_deltas.pinAfterRequest(&agent);
    try std.testing.expect(catalog_deltas.isPinned());

    var srv: @import("mcp_rpc.zig").Server = .{ .name = "late", .transport = .{ .dormant = .{ .cfg = .empty } } };
    var servers = [_]*@import("mcp_rpc.zig").Server{&srv};
    var tools = [_]mcp.Tool{try makeTool(a, "late", "ping", "late ping", "{\"type\":\"object\"}")};
    @import("mcp_registry_state.zig").set(&reg, .{ .servers = &servers, .tools = &tools });
    try std.testing.expectEqual(catalog_deltas.Action.rebuild_full, catalog_deltas.sync(&agent, true, false));
    try std.testing.expect(!catalog_deltas.isPinned());
}

test "skill_deltas: cumulative byte budget emits one terse notice until compaction resets it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    skill_deltas.resetForTest();
    defer skill_deltas.resetForTest();
    const prev_skills = skill_docs.g_skills;
    const prev_home = skill_docs.g_home;
    defer {
        skill_docs.g_skills = prev_skills;
        skill_docs.g_home = prev_home;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try Io.Dir.cwd().openDir(std.testing.io, ".", .{});
    defer orig.close(std.testing.io);
    defer _ = std.posix.system.fchdir(orig.handle);
    if (std.posix.system.fchdir(tmp.dir.handle) != 0) return error.ChdirFailed;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const initial = skill_docs.scanCurrent(io, a, true);
    skill_docs.g_skills = initial;
    skill_deltas.max_cumulative_bytes = 20;
    skill_deltas.noteBaked(io, initial, "", true, "");

    var reg = mcp.Registry.empty(std.testing.allocator, io);
    defer reg.deinit();
    var agent = rootAgent(a, &reg);
    try Io.Dir.cwd().createDirPath(io, ".harness/skills/one");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".harness/skills/one/SKILL.md", .data = "---\nname: one\ndescription: long enough to exceed tiny budget\n---\n\nbody\n" });
    skill_deltas.deliver(&agent);
    try std.testing.expectEqual(@as(usize, 1), agent.messages.items.len);
    const first = agent.messages.items[0].object.get("content").?.string;
    try std.testing.expect(std.mem.indexOf(u8, first, "delta budget reached") != null);

    // Second change inside the same epoch stays silent once budget note fired.
    try Io.Dir.cwd().createDirPath(io, ".harness/skills/two");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".harness/skills/two/SKILL.md", .data = "---\nname: two\ndescription: second change\n---\n\nbody\n" });
    skill_deltas.deliver(&agent);
    try std.testing.expectEqual(@as(usize, 1), agent.messages.items.len);
}
