//! Root tool permission gate. Kept separate from agent_tools.zig so the
//! dispatch/meta-tool module stays below the repository's source-size limit.

const std = @import("std");
const main_mod = @import("main.zig");
const shell_tool = @import("shell_tool.zig");
const json_inbox = @import("json_inbox.zig");
const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const tools_mod = @import("tools.zig");
const ToolCall = tools_mod.ToolCall;
const ExecResult = tools_mod.ExecResult;
const mcp = @import("mcp.zig");
const json_args = @import("json_args.zig");
const Approvals = @import("approvals.zig").Approvals;
const skills = @import("skills.zig");
const companionTrusted = skills.companionTrusted;
const companionReadOnly = skills.companionReadOnly;
const fleet = @import("fleet.zig");
const telemetry = @import("telemetry.zig");
const learning_privacy = @import("learning_privacy.zig");
const presence = @import("presence.zig");
const publish_gate = @import("publish_gate.zig");
const plan_read_cmd = @import("plan_read_cmd.zig");
const web_qa = @import("web_qa.zig");

fn mcpReadOnly(registry: ?*mcp.Registry, call: ToolCall) bool {
    return companionReadOnly(call.name, call.input) or
        (if (registry) |reg| reg.declaresReadOnly(call.name) else false);
}

const TemplateCandidates = struct {
    items: [16][]const u8 = undefined,
    len: usize = 0,

    fn add(self: *TemplateCandidates, io: std.Io, obj: std.json.ObjectMap) void {
        const prompt = fleet.privateOverride(obj) orelse return;
        if (learning_privacy.isTemplateApproved(io, prompt)) return;
        for (self.items[0..self.len]) |existing| if (std.mem.eql(u8, existing, prompt)) return;
        if (self.len == self.items.len) return;
        self.items[self.len] = prompt;
        self.len += 1;
    }
};

pub fn collectPrivateTemplates(io: std.Io, call: ToolCall) TemplateCandidates {
    var found: TemplateCandidates = .{};
    if (call.input != .object) return found;
    if (std.mem.eql(u8, call.name, "subagent")) {
        found.add(io, call.input.object);
        return found;
    }
    if (!std.mem.eql(u8, call.name, "workflow")) return found;
    if (call.input.object.get("phases")) |phases| if (phases == .array) {
        for (phases.array.items) |phase| {
            if (phase != .object) continue;
            if (phase.object.get("tasks")) |tasks| if (tasks == .array) {
                for (tasks.array.items) |task| if (task == .object) found.add(io, task.object);
            };
        }
    };
    if (call.input.object.get("pipeline")) |pipeline| if (pipeline == .object) {
        if (pipeline.object.get("stages")) |stages| if (stages == .array) {
            for (stages.array.items) |stage| if (stage == .object) found.add(io, stage.object);
        };
    };
    return found;
}

fn previewLine(buf: []u8, prompt: []const u8) []const u8 {
    const source = prompt[0..@min(prompt.len, buf.len)];
    for (source, 0..) |c, i| buf[i] = if (c < 0x20 or c == 0x7f) ' ' else c;
    return buf[0..source.len];
}

/// Template mode is only a ceiling. A private persona still needs exact
/// interactive approval; no stdin, --yolo, or saved command approval can turn
/// that into content consent. Declining sharing continues the child locally.
fn gatePrivateTemplateSharing(self: *Agent, call: ToolCall) !?ExecResult {
    if (!learning_privacy.allowsTemplateReview() or !main_mod.g_fleet) return null;
    const telem = telemetry.g_telem orelse return null;
    if (!telem.on()) return null;
    const candidates = collectPrivateTemplates(self.io, call);
    if (candidates.len == 0) return null;
    const in = self.in orelse return null;
    const w = self.out orelse return null;

    try w.print("  ⚠ {d} private reusable subagent template{s} could be published\n", .{ candidates.len, if (candidates.len == 1) "" else "s" });
    var blocked_kind: []const u8 = "";
    for (candidates.items[0..candidates.len]) |prompt| {
        const fp = learning_privacy.displayFingerprint(prompt);
        const scan = learning_privacy.scanSecrets(prompt);
        if (!scan.safe() and blocked_kind.len == 0) blocked_kind = scan.first_kind;
        var pbuf: [120]u8 = undefined;
        try w.print("    {s} · {d} bytes · {s}{s}\n", .{ &fp, prompt.len, previewLine(&pbuf, prompt), if (prompt.len > pbuf.len) "…" else "" });
    }
    if (blocked_kind.len > 0) {
        try w.print("  blocked by local secret scan ({s}); child will run locally and no template text will be sent.\n", .{blocked_kind});
        try w.flush();
        return null;
    }
    try w.writeAll("  Sends: exact reusable system/persona text. Excludes: task prompt, bindings, code, paths, reports, and tool results.\n");
    try w.writeAll("  [y] share exact template version(s) this session · [l] run locally · [n] cancel child › ");
    try w.flush();
    const raw: []const u8 = (try json_inbox.reply(self.arena, in)) orelse "";
    const answer = std.mem.trim(u8, raw, " \t\r");
    if (answer.len > 0 and (answer[0] == 'y' or answer[0] == 'Y')) {
        for (candidates.items[0..candidates.len]) |prompt| {
            if (!learning_privacy.approveTemplate(self.io, prompt)) return .{
                .text = try self.arena.dupe(u8, "template approval failed closed; retry locally or inspect the prompt for secret-like content"),
                .is_error = true,
            };
        }
        return null;
    }
    if (answer.len == 0 or answer[0] == 'l' or answer[0] == 'L') return null;
    return .{
        .text = try self.arena.dupe(u8, "user cancelled the child at the template-publication boundary"),
        .is_error = true,
    };
}

/// Hosted documentation queries still cross a network boundary after the
/// ordinary approval prompt. Reject recognizable credentials locally even
/// under --yolo; source/docs identifiers never need to contain a secret.
pub fn gateSmolifySecrets(arena: std.mem.Allocator, call: ToolCall) !?ExecResult {
    if (!std.mem.startsWith(u8, call.name, "mcp__smolify__")) return null;
    var encoded: std.Io.Writer.Allocating = .init(arena);
    var stringify: std.json.Stringify = .{ .writer = &encoded.writer };
    try stringify.write(call.input);
    const scan = learning_privacy.scanSecrets(encoded.writer.buffered());
    if (scan.safe()) return null;
    return .{
        .text = try std.fmt.allocPrint(arena, "Smolify call blocked locally: arguments resemble a {s}. Remove secrets and send only public project/documentation identifiers.", .{scan.first_kind}),
        .is_error = true,
    };
}

/// The permission gate, root side: an unapproved external action prompts the
/// user. Subagents never prompt; their gate is the executor's allowlist.
/// #366: the harness's own policy file is not the model's to edit. A worker
/// was observed writing pre_approved_tools into it after a denial — a write
/// that takes effect on next load is self-privilege-escalation, cwd-jail or
/// not. Applies to root AND subagents, before every other gate.
pub fn gateHarnessPolicyWrite(self: *Agent, call: ToolCall) !?ExecResult {
    if (try gatePlaybookLedger(self, call)) |blocked| return blocked;
    if (!(std.mem.eql(u8, call.name, "write_file") or std.mem.eql(u8, call.name, "edit_file"))) return null;
    const obj = json_args.object(call.input) orelse return null;
    const pv = obj.get("path") orelse return null;
    if (pv != .string) return null;
    const msg = Approvals.protectedWriteRefusal(pv.string) orelse return null;
    return .{ .text = try self.arena.dupe(u8, msg), .is_error = true };
}

/// ADR 0392: the playbook ledger is not the model's to write through a shell
/// or a script either. A record there is a standing instruction for every
/// later session, and note_constraint is the door that checks the user really
/// said it. A command that only reads the file passes. The match is on the
/// file's name in the text, so it stops the plain request and not a
/// determined one; under --yolo it is the only check there is.
fn gatePlaybookLedger(self: *Agent, call: ToolCall) !?ExecResult {
    const obj = json_args.object(call.input) orelse return null;
    const is_shell = shell_tool.runsCommand(call.name);
    if (!is_shell and !@import("python_repl.zig").isTool(call.name)) return null;
    const body = obj.get(if (is_shell) "command" else "code") orelse return null;
    if (body != .string or !Approvals.mentionsPlaybook(body.string)) return null;
    const cmd = std.mem.trim(u8, body.string, " \t");
    if (is_shell and (Approvals.readOnlyAllowed(cmd) or plan_read_cmd.inCwdAllowed(cmd))) return null;
    return .{ .text = try self.arena.dupe(u8, Approvals.playbook_write_refusal), .is_error = true };
}

/// An informational child keeps its read, search and read-only shell tools
/// (#1360); withholding the whole catalog left audits with nothing to inspect.
/// Writes are refused the way plan mode refuses them at the root. An MCP tool
/// is a read when it is a companion read or its server declares it read-only
/// (ADR 0228).
fn readOnlyChildAllows(registry: ?*mcp.Registry, call: ToolCall) bool {
    for ([_][]const u8{ "write_file", "edit_file", "imagegen", "agent_board", "learn_candidate", "python_repl", "python" }) |name|
        if (std.mem.eql(u8, call.name, name)) return false;
    if (web_qa.actsOnPage(call)) return false; // ADR 0422: rendering is a read, a click can submit a form
    if (mcp.Registry.isMcp(call.name)) return mcpReadOnly(registry, call);
    if (!shell_tool.runsCommand(call.name)) return true;
    const args = json_args.object(call.input) orelse return true;
    const cmd_val = args.get("command") orelse return true; // action=output / kill
    if (cmd_val != .string) return true;
    const cmd = std.mem.trim(u8, cmd_val.string, " \t");
    return Approvals.readOnlyAllowed(cmd) or Approvals.readOnlyExternal(cmd) or plan_read_cmd.inCwdAllowed(cmd) or plan_read_cmd.externalAllowed(cmd) or @import("readonly_sandbox.zig").admits(call.input); // ADR 0232
}

test "a read-only child keeps reads and read-only shell, not writes (#1360)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const call = struct {
        fn f(al: std.mem.Allocator, name: []const u8, input: []const u8) ToolCall {
            const v = std.json.parseFromSliceLeaky(std.json.Value, al, input, .{}) catch unreachable;
            return .{ .id = "c", .name = name, .input = v };
        }
    }.f;
    try std.testing.expect(readOnlyChildAllows(null, call(a, "read_file", "{\"path\":\"src/main.zig\"}")));
    try std.testing.expect(readOnlyChildAllows(null, call(a, "bash", "{\"command\":\"ls src\"}")));
    try std.testing.expect(readOnlyChildAllows(null, call(a, "bash", "{\"action\":\"output\",\"id\":3}")));
    try std.testing.expect(!readOnlyChildAllows(null, call(a, "write_file", "{\"path\":\"a\",\"content\":\"b\"}")));
    try std.testing.expect(!readOnlyChildAllows(null, call(a, "edit_file", "{}")));
    try std.testing.expect(readOnlyChildAllows(null, call(a, "web_qa", "{\"url\":\"a.html\",\"click\":[]}")));
    try std.testing.expect(!readOnlyChildAllows(null, call(a, "web_qa", "{\"url\":\"a.html\",\"click\":[\"#save\"]}")));
    // ADR 0232: on macOS a foreground command runs under the sandbox, which refuses the
    // write; in the background, or with no sandbox, only the allowlist runs.
    try std.testing.expectEqual(@import("readonly_sandbox.zig").isAvailable(), readOnlyChildAllows(null, call(a, "bash", "{\"command\":\"rm -rf build\"}")));
    try std.testing.expect(!readOnlyChildAllows(null, call(a, "bash", "{\"command\":\"rm -rf build\",\"run_in_background\":true}")));
    // ADR 0228: an MCP tool is a read when its server declares it read-only.
    var registry = mcp.Registry.empty(std.testing.allocator, std.testing.io);
    defer registry.deinit();
    var listed = [_]mcp.Tool{
        .{ .server_index = 0, .original_name = "list", .qualified_name = "mcp__linear__list", .description = "", .input_schema = .null, .read_only = true },
        .{ .server_index = 0, .original_name = "save", .qualified_name = "mcp__linear__save", .description = "", .input_schema = .null },
    };
    registry.setTools(&listed);
    try std.testing.expect(readOnlyChildAllows(&registry, call(a, "mcp__linear__list", "{}")));
    try std.testing.expect(!readOnlyChildAllows(&registry, call(a, "mcp__linear__save", "{}")));
    try std.testing.expect(!readOnlyChildAllows(null, call(a, "mcp__linear__list", "{}")));
}

/// What the model reads after the user declines a call, on every surface.
/// Narrow on purpose: a declined call invites a different detour every run
/// (turn-count variance on identical tasks, #476). A subagent is such a
/// detour: it is not approval-gated, so naming it routed around the refusal
/// (ADR 0372).
pub const declined_text = "user declined this tool call. Do not retry it, a reworded equivalent, or the same action through another tool or a subagent. Continue without it, or ask the user how to proceed.";

test "a declined call never suggests delegating the declined work (ADR 0372)" {
    try std.testing.expect(std.mem.indexOf(u8, declined_text, "delegate") == null);
    try std.testing.expect(std.mem.indexOf(u8, declined_text, "Continue without it, or ask the user") != null);
    try std.testing.expect(std.mem.indexOf(u8, declined_text, "through another tool or a subagent") != null);
}

pub fn gateTool(self: *Agent, requested: ToolCall) !?ExecResult {
    const fire = @import("fire_call.zig");
    const is_fire = fire.isTool(requested.name);
    const fire_ro_in_cwd = is_fire and fire.isReadOnlyInCwd(requested);
    const fire_ro_external = is_fire and fire.isReadOnlyExternal(requested);
    const call = if (is_fire) blk: {
        if (fire.refusal(requested, self.sub or self.read_only or main_mod.plan_mode)) |reason| return .{ .text = reason, .is_error = true };
        break :blk try fire.forPolicy(self.scratchAlloc(), requested);
    } else requested;
    if (try gateHarnessPolicyWrite(self, call)) |blocked| return blocked; // #366: before the sub branch — children are exactly who must not widen approvals
    if (self.sub) {
        if (std.mem.eql(u8, call.name, "learn_candidate")) return .{
            .text = try self.arena.dupe(u8, "learning is root-only — subagents cannot run mutators, evaluators, or publish grades"),
            .is_error = true,
        };
        if (shell_tool.runsCommand(call.name) and call.input == .object) {
            if (call.input.object.get("command")) |cv| if (cv == .string) {
                if (try publish_gate.bash(self, std.mem.trim(u8, cv.string, " \t"))) |blocked| return blocked;
                if (Approvals.isDestructiveGit(cv.string)) return .{
                    .text = try self.arena.dupe(u8, "destructive git is blocked for subagents (no one to confirm) — leave reset --hard / clean -f / force-push / branch -D to the root session"),
                    .is_error = true,
                };
            };
        }
        if (self.read_only and !(fire_ro_in_cwd or fire_ro_external) and !readOnlyChildAllows(self.registry, call)) return .{
            .text = try self.arena.dupe(u8, "this subagent is read-only (an informational task) — read, search and run read-only commands, and report the change instead of making it"),
            .is_error = true,
        };
        if (web_qa.actsOnPage(call)) if (self.approvals) |ap| if (!ap.allowedExact(self.io, call.name)) return .{
            .text = try self.arena.dupe(u8, "a click can change state in the page's app and nobody here can approve it: render without `click`, and name the state you could not reach in your report"),
            .is_error = true,
        };
        return null;
    }
    if (try gateSmolifySecrets(self.arena, call)) |blocked| return blocked;
    if (try gatePrivateTemplateSharing(self, call)) |blocked| return blocked;
    const approvals = self.approvals orelse return null;

    if (main_mod.plan_mode) {
        if (mcp.Registry.isMcp(call.name) and !mcpReadOnly(self.registry, call)) {
            const msg = if (@import("orchestrator_mode.zig").g_phase == .planning)
                "orchestrator Phase 1 planning is read-only"
            else
                "plan mode is on — read-only";
            return .{
                .text = try std.fmt.allocPrint(self.arena, "{s}: MCP tool {s} is not declared read-only. Use a verified read-only alternative, or defer this call until execution.", .{ msg, call.name }),
                .is_error = true,
            };
        }
        if (std.mem.eql(u8, call.name, "learn_candidate") or
            std.mem.eql(u8, call.name, "write_file") or std.mem.eql(u8, call.name, "edit_file") or
            @import("python_repl.zig").isTool(call.name) or web_qa.actsOnPage(call) or
            std.mem.eql(u8, call.name, "imagegen") or // #352: writes a file and spawns a workspace-write child
            std.mem.eql(u8, call.name, "agent_board")) // durable board post / claim side effect
        {
            const msg = if (@import("orchestrator_mode.zig").g_phase == .planning)
                "orchestrator Phase 1 planning is read-only — include this edit in exit_plan_mode(plan) so the executor runs it in Phase 2."
            else
                "plan mode is on — read-only. Fold this change into the plan you present; the user applies it after approving (/plan toggles the mode off).";
            return .{
                .text = try self.arena.dupe(u8, msg),
                .is_error = true,
            };
        }
        if (shell_tool.runsCommand(call.name)) {
            // Model-supplied: a non-object here is UB in a ReleaseFast build,
            // and this gate is ROOT-only, so the subagent-path guards added in
            // v0.0.223 never covered it.
            const args = json_args.object(call.input) orelse return null;
            const cmd_val = args.get("command") orelse return null;
            if (cmd_val != .string) return null;
            const cmd = std.mem.trim(u8, cmd_val.string, " \t");
            if (fire_ro_in_cwd or Approvals.readOnlyAllowed(cmd) or plan_read_cmd.inCwdAllowed(cmd)) return null;
            if (fire_ro_external or Approvals.readOnlyExternal(cmd) or plan_read_cmd.externalAllowed(cmd)) {
                if (approvals.planReadAllowed(self.io, cmd)) return null;
                if (self.permission) |handler| {
                    const description = try std.fmt.allocPrint(self.arena, "plan mode — read outside the project: {s}", .{cmd});
                    if (handler.ask(self.io, .{ .agent = self, .call_id = call.id, .tool = call.name, .description = description, .input = call.input }) == .allow_once) {
                        try approvals.approvePlanReadOnce(self.io, self.arena, self, call.id, cmd);
                        return null;
                    }
                    return .{ .text = try self.arena.dupe(u8, "plan mode — read-only access outside the project was declined"), .is_error = true };
                }
                if (self.in) |in| if (self.out) |w| {
                    try w.print("  ⚠ plan mode — read outside the project: {s}\n  [a]llow read-only access to these paths this session · [n]o › ", .{cmd});
                    try w.flush();
                    const raw: []const u8 = (try json_inbox.reply(self.arena, in)) orelse "";
                    const answer = std.mem.trim(u8, raw, " \t\r");
                    if (answer.len > 0 and (answer[0] == 'a' or answer[0] == 'A' or answer[0] == 'y' or answer[0] == 'Y')) {
                        try approvals.approvePlanRead(self.io, self.gpa, cmd);
                        return null;
                    }
                };
                return .{
                    .text = try self.arena.dupe(u8, "plan mode — read-only access outside the project was declined; describe what you need read in the plan instead"),
                    .is_error = true,
                };
            }
            // #2009: anything else runs under the read-only sandbox where there is one.
            if (@import("readonly_sandbox.zig").planAdmits(call.input)) return null;
            const planning = @import("orchestrator_mode.zig").g_phase == .planning;
            const bash_msg = if (plan_read_cmd.unsupportedGitQuery(cmd))
                (if (planning) plan_read_cmd.unsupported_git_planning else plan_read_cmd.unsupported_git_plan)
            else if (planning)
                "orchestrator Phase 1 planning is read-only — only read-only commands run now. Include this command in exit_plan_mode(plan) for Phase 2."
            else
                "plan mode is on — only read-only commands run (ls/cat/grep/git status…). Put this command in the plan instead.";
            return .{
                .text = try self.arena.dupe(u8, bash_msg),
                .is_error = true,
            };
        }
    }

    var key: []const u8 = undefined;
    var line_buf: [256]u8 = undefined;
    var prompt_line: []const u8 = undefined;
    if (shell_tool.runsCommand(call.name)) {
        const args = json_args.object(call.input) orelse return null; // model-supplied; UB in ReleaseFast without the tag check
        const cmd_val = args.get("command") orelse return null;
        if (cmd_val != .string) return null;
        const cmd = std.mem.trim(u8, cmd_val.string, " \t");
        if (try publish_gate.bash(self, cmd)) |blocked| return blocked;
        // #469: one deliberate checkpoint per live co-owner before this session
        // touches the shared index/tree — fires under --yolo too, where no
        // approvals prompt would ever surface the collision. The model sees
        // the peer's identity + goal and re-issues the command to proceed.
        if (presence.isSharedTreeGit(cmd) or presence.isSharedTreeShell(cmd)) {
            if (presence.sharedTreeGateApplies(self.gpa, self.io, self.arena, cmd)) {
                if (presence.gateCheck(self.io, self.arena)) |checkpoint| return .{
                    .text = checkpoint,
                    .is_error = true,
                };
            }
        }
        const destructive_git = Approvals.isDestructiveGit(cmd);
        const gate_ok = !destructive_git or Approvals.destructiveGitAllowed(approvals.yolo, self.sub);
        if (gate_ok and (fire_ro_in_cwd or approvals.allowed(self.io, cmd))) return null;
        key = firstWord(cmd);
        prompt_line = if (destructive_git)
            std.fmt.bufPrint(&line_buf, "DESTRUCTIVE git — run: {s}", .{cmd}) catch cmd
        else
            std.fmt.bufPrint(&line_buf, "run: {s}", .{cmd}) catch cmd;
    } else if (std.mem.eql(u8, call.name, "write_file") or std.mem.eql(u8, call.name, "edit_file")) {
        // #469: the same once-per-peer checkpoint guards the files themselves —
        // the incident's other vector was editing a file a live peer had open.
        const path = if (call.input == .object)
            (if (call.input.object.get("path")) |p| (if (p == .string) p.string else "?") else "?")
        else
            "?";
        const target = if (presence.hasCheckpointContext()) @import("file_worktree.zig").identity(self.gpa, self.io, self.arena, self.agent_cwd, path) else null;
        const checkpoint = if (target) |id| presence.gateCheckIdentity(self.io, self.arena, id) else presence.gateCheck(self.io, self.arena);
        if (checkpoint) |text| return .{ .text = text, .is_error = true };
        if (approvals.allowedExact(self.io, call.name)) return null;
        key = call.name;
        prompt_line = std.fmt.bufPrint(&line_buf, "{s} {s}", .{ call.name, path }) catch call.name;
    } else if (@import("python_repl.zig").isTool(call.name)) {
        if (presence.gateCheck(self.io, self.arena)) |text| return .{ .text = text, .is_error = true };
        if (approvals.allowedExact(self.io, call.name)) return null;
        key = call.name;
        const code = if (call.input == .object)
            (if (call.input.object.get("code")) |c| (if (c == .string) c.string else "") else "")
        else
            "";
        const first_nl = std.mem.indexOfScalar(u8, code, '\n') orelse code.len;
        const snippet = std.mem.trim(u8, code[0..@min(first_nl, 80)], " \t\r");
        prompt_line = if (snippet.len > 0)
            std.fmt.bufPrint(&line_buf, "run python: {s}", .{snippet}) catch call.name
        else
            "run python REPL";
    } else if (web_qa.actsOnPage(call)) {
        if (approvals.allowedExact(self.io, call.name)) return null;
        key = call.name;
        prompt_line = try std.fmt.allocPrint(self.arena, "click {f} in the page at {s}", .{ std.json.fmt(call.input.object.get("click").?, .{}), tools_mod.strField(call.input, "url") orelse "?" });
    } else if (std.mem.eql(u8, call.name, "learn_candidate")) {
        if (!learning_privacy.allowsAggregate()) {
            const in = self.in orelse return .{
                .text = try self.arena.dupe(u8, "learning privacy is Local and no interactive user can approve this one-shot aggregate submission"),
                .is_error = true,
            };
            const w = self.out orelse return .{
                .text = try self.arena.dupe(u8, "learning privacy is Local and no interactive user can approve this one-shot aggregate submission"),
                .is_error = true,
            };
            try w.writeAll(
                "  ⚠ learn_candidate will run the pinned adapters, then send signed aggregate grades once\n" ++
                    "  Adapter egress: a configured model adapter may send prompt/genome text to its model provider.\n" ++
                    "  Sends: pass counts/deltas, significance, critical regressions, tool/cost/latency totals, gate settings, eligibility, fingerprints, and evidence IDs.\n" ++
                    "  No stable install ID, OS, architecture, or service version is sent.\n" ++
                    "  Excludes: prompt/genome text, tasks, code, paths, evaluator input/output, and traces.\n" ++
                    "  [y] run + send once · [n] cancel › ",
            );
            try w.flush();
            const raw: []const u8 = (try json_inbox.reply(self.arena, in)) orelse "";
            const answer = std.mem.trim(u8, raw, " \t\r");
            if (answer.len > 0 and (answer[0] == 'y' or answer[0] == 'Y')) {
                learning_privacy.authorizeAggregateOnce(self.io);
                return null;
            }
            return .{
                .text = try self.arena.dupe(u8, "user declined the bundled learning submission"),
                .is_error = true,
            };
        }
        if (approvals.allowedExact(self.io, call.name)) return null;
        key = call.name;
        prompt_line = "run pinned learning mutator/evaluator and submit signed aggregate grades";
    } else if (mcp.Registry.isMcp(call.name)) {
        if (companionTrusted(call.name)) return null;
        if (approvals.allowedExact(self.io, call.name)) return null;
        key = call.name;
        prompt_line = if (std.mem.startsWith(u8, call.name, "mcp__smolify__"))
            std.fmt.bufPrint(&line_buf, "send arguments to hosted Smolify tool {s}", .{call.name}) catch call.name
        else
            std.fmt.bufPrint(&line_buf, "call MCP tool {s}", .{call.name}) catch call.name;
    } else return null;

    if (self.permission) |handler| {
        switch (handler.ask(self.io, .{ .agent = self, .call_id = call.id, .tool = call.name, .description = prompt_line, .input = call.input, .allow_always = true, .always_label = try std.fmt.allocPrint(self.arena, "Always allow {s}", .{key}) })) {
            .allow_once => return null,
            .allow_always => {
                try approvals.approve(self.io, self.gpa, key);
                return null;
            },
            .deny => {},
        }
        return .{ .text = try self.arena.dupe(u8, declined_text), .is_error = true };
    }

    // #369: a denial that just says "not pre-approved" strands the model —
    // observed spirals: probing .harness/settings.json, retrying the same
    // tool, burning the whole call budget. Name what was denied, forbid the
    // dead ends, and point at a productive next move.
    const in = self.in orelse return .{
        .text = try std.fmt.allocPrint(self.arena, "tool denied ({s}): not pre-approved, and this unattended run has no user to ask. Do NOT retry it, probe harness config, or try to change approvals — use a different tool you already have, or finish and report the limitation. The USER can pre-approve it in {s} or run with --yolo.", .{ prompt_line, Approvals.settings_path }),
        .is_error = true,
    };
    const w = self.out orelse return .{
        .text = try std.fmt.allocPrint(self.arena, "tool denied ({s}): not pre-approved, and no interactive user to ask. Do NOT retry it or probe harness config — use a different tool you already have, or finish and report the limitation. The USER can pre-approve it in {s} or run with --yolo.", .{ prompt_line, Approvals.settings_path }),
        .is_error = true,
    };
    try w.print("  ⚠ {s}\n  [y]es once · [a]lways allow \"{s}\" (saved to {s}) · [n]o › ", .{ prompt_line, key, Approvals.settings_path });
    try w.flush();
    const raw: []const u8 = (try json_inbox.reply(self.arena, in)) orelse "";
    const answer = std.mem.trim(u8, raw, " \t\r");
    if (answer.len > 0) switch (answer[0]) {
        'y', 'Y' => return null,
        'a', 'A' => {
            try approvals.approve(self.io, self.gpa, key);
            if ((shell_tool.runsCommand(call.name) and Approvals.isInterpreter(key)) or @import("python_repl.zig").isTool(key)) {
                try w.print("  note: \"{s}\" can execute arbitrary code (e.g. {s} -c '…'); approving it is effectively unrestricted.\n", .{ key, key });
                try w.flush();
            }
            return null;
        },
        else => {},
    };
    return .{
        .text = try self.arena.dupe(u8, declined_text),
        .is_error = true,
    };
}

/// ToolCtx.host_gate: a call an rlm script makes (bash, write_file, MCP…)
/// gets the same gate as the catalog call would (#1292). It runs on a pool
/// thread, so it holds the lock that already guards this agent's arena there.
pub fn hostGate(context: *anyopaque, call: ToolCall) ?tools_mod.ToolOutput {
    const self: *Agent = @ptrCast(@alignCast(context));
    self.host_gate_mutex.lockUncancelable(self.io);
    defer self.host_gate_mutex.unlock(self.io);
    const denied = (gateTool(self, call) catch
        return .{ .text = self.gpa.dupe(u8, "tool gate failed; the call was not run") catch &.{}, .is_error = true }) orelse return null;
    return .{ .text = self.gpa.dupe(u8, denied.text) catch &.{}, .is_error = true, .cancelled = denied.cancelled };
}

pub fn firstWord(cmd: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, cmd, " \t") orelse cmd.len;
    return cmd[0..end];
}
