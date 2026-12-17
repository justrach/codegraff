//! `doctor --compat`: derive the request contract without resolving credentials,
//! fetching catalogs, starting a bridge, or sending a probe. Never serialize a Provider.
const std = @import("std");
const providers = @import("provider.zig");
const policy = @import("route_compat.zig");
const Str = []const u8;
const eq = std.mem.eql;

const Route = struct {
    provider: Str,
    model: Str,
    catalogued: bool,
    wire: enum { responses, messages, interactions, chat, claude_agent },
    tools: enum { function, tool_use, mcp_bridge },
    parallel: enum { request_with_fallback, provider_default },
    effort_control: bool,
    final_schema: policy.Format,
    context_tokens: u64,
    compact_at_tokens: u64,
    tool_result_cap_bytes: usize,

    fn describe(spec: providers.ProviderSpec, model: Str) Route {
        const keys: providers.Keys = .{ .values = @splat(null) };
        const p = keys.build(spec, "", model);
        const bridge = eq(u8, p.id, "claude-agent");
        const claude = @import("claude_wire.zig");
        return .{
            .provider = p.id,
            .model = p.model,
            .catalogued = @import("pricing.zig").providerModelInTable(p.id, p.model),
            .wire = switch (p.kind) {
                .responses => .responses,
                .openai => .chat,
                .anthropic => if (bridge) .claude_agent else .messages,
                .interactions => .interactions,
            },
            .tools = if (bridge) .mcp_bridge else if (p.kind == .anthropic) .tool_use else .function,
            .parallel = if (policy.parallelOption(p, false)) .request_with_fallback else .provider_default,
            .effort_control = if (p.kind == .anthropic and claude.isClaudeApi(p.id, p.model)) claude.takesEffort(model) else @import("schema.zig").providerTakesEffort(p.kind, p.id, model),
            .final_schema = policy.formatting(p, false),
            .context_tokens = p.context,
            .compact_at_tokens = p.compactAt(),
            .tool_result_cap_bytes = p.perOutputCap(),
        };
    }
};

fn checked(model: Str) Str {
    if (model.len == 0 or !std.unicode.utf8ValidateSlice(model) or std.mem.trim(u8, model, &std.ascii.whitespace).len == 0)
        std.process.fatal("doctor --compat: expected a model name", .{});
    for (model) |byte| if (std.ascii.isControl(byte)) std.process.fatal("doctor --compat: invalid model name", .{});
    return model;
}

pub fn command(io: std.Io, arena: std.mem.Allocator, env: anytype, flags: @import("args.zig").Flags) !void {
    if (flags.positionals.items.len != 1) std.process.fatal("usage: graff doctor --compat [--model provider/model] [--json]", .{});
    const compact = @import("compact_at.zig");
    compact.applyEnv(env.get("GRAFF_COMPACT_PCT"));
    compact.applyStartup(io, arena);
    var routes: std.ArrayList(Route) = .empty;
    const Selection = enum { explicit, saved, defaults };
    var selection: Selection = .defaults;
    if (flags.model_flag) |query| {
        selection = .explicit;
        const name = std.mem.trim(u8, query, " \t");
        if (@import("catalog_selection.zig").explicitProvider(name)) |id| {
            const spec = providers.specFor(id).?;
            const model = if (std.mem.indexOfAny(u8, name, " /\t")) |i| checked(std.mem.trim(u8, name[i + 1 ..], " \t")) else spec.default_model;
            try routes.append(arena, Route.describe(spec, model));
        } else {
            // A bare model can be offered by several providers. Show each
            // match instead of guessing a seat from an uninspected login.
            const ids = try arena.alloc(Str, providers.specCount());
            for (providers.catalogProvidersFor(ids, checked(name))) |id| try routes.append(arena, Route.describe(providers.specFor(id).?, name));
            if (routes.items.len == 0) std.process.fatal("doctor --compat: unknown model; specify --model provider/model", .{});
        }
    } else if (@import("serde.zig").loadModel(io, arena, env.get("HOME") orelse "")) |saved| {
        const spec = providers.specFor(saved.pid) orelse std.process.fatal("doctor --compat: saved route unavailable offline; specify --model provider/model", .{});
        selection = .saved;
        try routes.append(arena, Route.describe(spec, checked(saved.model)));
    } else {
        for (0..providers.specCount()) |i| {
            const spec = providers.specAt(i).?;
            try routes.append(arena, Route.describe(spec, spec.default_model));
        }
    }
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    const w = &stdout.interface;
    if (@import("main.zig").json_mode) {
        try std.json.Stringify.value(.{ .offline = true, .selection = selection, .routes = routes.items }, .{}, w);
        try w.writeByte('\n');
    } else {
        try w.print("Offline request policy ({s}); credentials and endpoint support not tested.\n", .{@tagName(selection)});
        for (routes.items) |r| {
            try w.print("{s}/{s}{s} [{s}]  tools={s}  parallel={s}  effort={s}  final_schema={s}\n", .{ r.provider, r.model, if (r.catalogued) "" else " (not in local catalog)", @tagName(r.wire), @tagName(r.tools), @tagName(r.parallel), if (r.effort_control) "yes" else "no", @tagName(r.final_schema) });
            try w.print("  context={d} tokens  compact_at={d} tokens  tool_result_cap={d} bytes\n", .{ r.context_tokens, r.compact_at_tokens, r.tool_result_cap_bytes });
        }
    }
    try w.flush();
}
