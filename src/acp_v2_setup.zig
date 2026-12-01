//! ACP November Preview setup/config shapes (schema-v2.0.0-beta.4).
//! Legacy selectors and commands stay unchanged internally and on the v1 wire.
const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;
const engine = @import("acp_engine.zig");
const proto = @import("acp_protocol.zig");
const util = @import("util.zig");

/// A malformed selector must fail the request rather than disappear from the
/// advertised configuration. Preview select values are unique and nonempty,
/// and the selected value must really be among the choices.
pub fn validateOptions(options: []const engine.ConfigOption) !void {
    for (options, 0..) |opt, i| {
        if (opt.id.len == 0 or !std.mem.eql(u8, opt.type, "select") or opt.options.len == 0)
            return error.InvalidConfigOption;
        for (options[0..i]) |prior| if (std.mem.eql(u8, prior.id, opt.id)) return error.InvalidConfigOption;
        var selected = false;
        for (opt.options, 0..) |value, j| {
            for (opt.options[0..j]) |prior| if (std.mem.eql(u8, prior.value, value.value)) return error.InvalidConfigOption;
            if (std.mem.eql(u8, value.value, opt.currentValue)) selected = true;
        }
        if (!selected) return error.InvalidConfigOption;
    }
}

const ConfigOptions = struct {
    items: []const engine.ConfigOption,

    pub fn jsonStringify(self: @This(), s: anytype) !void {
        try s.beginArray();
        for (self.items) |opt| try s.write(.{
            .configId = opt.id,
            .name = opt.name,
            .category = if (std.mem.eql(u8, opt.category, "speed")) "_speed" else opt.category,
            .type = "select",
            .currentValue = opt.currentValue,
            .options = opt.options,
        });
        try s.endArray();
    }
};

pub fn configOptions(options: []const engine.ConfigOption) ConfigOptions {
    return .{ .items = options };
}

const Commands = struct {
    items: []const proto.AvailableCommand,

    pub fn jsonStringify(self: @This(), s: anytype) !void {
        try s.beginArray();
        for (self.items) |cmd| try s.write(.{
            .type = "command",
            .name = cmd.name,
            .description = cmd.description,
            .input = .{ .type = "text", .hint = cmd.input.hint },
        });
        try s.endArray();
    }
};

pub fn availableCommands(commands: []const proto.AvailableCommand) Commands {
    return .{ .items = commands };
}

pub fn writeNewResult(w: *Io.Writer, req: proto.Request, sid: []const u8, options: []const engine.ConfigOption, commands: []const proto.AvailableCommand, meta: anytype) !void {
    if (req.id == null) return;
    const common = .{ .sessionId = sid, .configOptions = configOptions(options), .availableCommands = availableCommands(commands) };
    if (@TypeOf(meta) == @TypeOf(null)) return proto.writeResult(w, req.id, common);
    return proto.writeResult(w, req.id, .{ .sessionId = sid, .configOptions = common.configOptions, .availableCommands = common.availableCommands, ._meta = meta });
}

pub fn writeResumeResult(w: *Io.Writer, req: proto.Request, options: []const engine.ConfigOption, commands: []const proto.AvailableCommand, meta: anytype) !void {
    if (req.id == null) return;
    try proto.writeResult(w, req.id, .{ .configOptions = configOptions(options), .availableCommands = availableCommands(commands), ._meta = meta });
}

/// Reject setup we cannot honor before workspace changes or MCP side effects.
/// A valid server whose connection fails at runtime still does not fail setup.
pub fn validateSessionSetup(params: ?Value, can_attach_mcp: bool) ?[]const u8 {
    const p = params orelse return "Invalid session setup parameters";
    if (p != .object) return "Invalid session setup parameters";
    const cwd = util.strFieldObj(p.object, "cwd") orelse return "Invalid session workspace";
    if (!std.fs.path.isAbsolute(cwd)) return "Invalid session workspace";
    if (p.object.get("systemPrompt")) |system| if (system != .null) return "Client-provided system prompts are not supported";
    if (p.object.get("additionalDirectories")) |dirs| {
        if (dirs != .null and (dirs != .array or dirs.array.items.len != 0)) return "Additional workspace roots are not supported";
    }
    const list = p.object.get("mcpServers") orelse return null;
    if (list == .null) return null;
    if (list != .array) return "Invalid mcpServers";
    for (list.array.items, 0..) |entry, i| {
        if (!can_attach_mcp) return "MCP server transport was not advertised";
        if (entry != .object) return "Invalid MCP server";
        const name = util.strFieldObj(entry.object, "name") orelse return "Invalid MCP server name";
        if (name.len == 0) return "Invalid MCP server name";
        for (list.array.items[0..i]) |previous| {
            if (previous == .object) if (util.strFieldObj(previous.object, "name")) |other| {
                if (std.mem.eql(u8, name, other)) return "Duplicate MCP server name";
            };
        }
        const kind = util.strFieldObj(entry.object, "type") orelse return "MCP server requires a type";
        if (std.mem.eql(u8, kind, "stdio")) {
            const command = util.strFieldObj(entry.object, "command") orelse return "Invalid MCP stdio command";
            if (!std.fs.path.isAbsolute(command)) return "MCP stdio command must be an absolute path";
            if (!validArray(entry.object.get("args"), false) or !validArray(entry.object.get("env"), true)) return "Invalid MCP stdio args or env";
        } else if (std.mem.eql(u8, kind, "http")) {
            const url = util.strFieldObj(entry.object, "url") orelse return "Invalid MCP HTTP URL";
            const uri = std.Uri.parse(url) catch return "Invalid MCP HTTP URL";
            if (uri.host == null or !(std.ascii.eqlIgnoreCase(uri.scheme, "http") or std.ascii.eqlIgnoreCase(uri.scheme, "https"))) return "Invalid MCP HTTP URL";
            if (!validArray(entry.object.get("headers"), true)) return "Invalid MCP HTTP headers";
        } else return "MCP server transport was not advertised";
    }
    return null;
}

fn validArray(maybe: ?Value, pairs: bool) bool {
    const list = maybe orelse return true;
    if (list == .null) return true;
    if (list != .array) return false;
    for (list.array.items) |item| {
        if (pairs) {
            if (item != .object or util.strFieldObj(item.object, "name") == null or util.strFieldObj(item.object, "value") == null) return false;
        } else if (item != .string) return false;
    }
    return true;
}
