//! Server-side autocompaction for the Responses wire (codex / OpenAI family).
//!
//! Verified against the live codex backend (gpt-5.6-sol, ChatGPT OAuth,
//! store:false): it honors `context_management: [{"type":"compaction",
//! "compact_threshold":N}]` — when the rendered window crosses N the server
//! runs a compaction pass IN-STREAM and emits opaque `compaction` output items
//! (Fernet-encrypted state blobs). Those items flow through parseResponses and
//! stepResponses into history untouched, so no ingestion change was needed.
//! Sending only the latest blob + a new message continues the conversation
//! with full recall (probe: .graff/scratch/compact_continue.py), which is the
//! docs' "drop items before the most recent compaction item" latency rule.
//!
//! Policy split vs the client-side path (agent_compact.zig):
//!   - .responses providers: autocompact prunes local history to the newest
//!     server blob (zero model calls, near-lossless); near the wall (95%) a
//!     first-party route forces a server pass. Manual /compact uses OpenAI's
//!     standalone endpoint or Codex's forced in-stream directive. With the
//!     server arm on, those routes never fall back to a client summary
//!     (serverOnly); GRAFF_SERVER_COMPACT=0 is the opt-out.
//!   - every other provider kind: unchanged legacy policy.
//!
//! Before replacing history, retain a private checkpoint so rejected opaque
//! state can be expanded back into its original input without losing context.

const std = @import("std");
const Io = std.Io;
const main_mod = @import("main.zig");
const Agent = @import("agent.zig").Agent;
const Provider = @import("provider.zig").Provider;
const http = @import("http.zig");
const telemetry = @import("telemetry.zig");
const goal_flow = @import("goal_flow.zig");
const compact_cut = @import("compact_cut.zig");
const task = @import("server_compact_task.zig");

/// GRAFF_SERVER_COMPACT=0/false/off forces the client arm, =1 the server arm
/// (session_settings.applyEnvKnobs). Default: server. The #compact-ab
/// experiment concluded — the server blob is recall-safe — so every eligible
/// provider takes the server path unless this knob opts out.
pub var g_server_compact_override: ?bool = null;

/// Is the server-compaction path active for this provider?
pub fn enabled(p: Provider) bool {
    if (p.kind != .responses) return false;
    if (manualRoute(p) == .local and p.serverCompactUrl() == null) return false;
    return g_server_compact_override orelse true;
}

/// The root on an orchestrator hand-off's executor seat (#1906): it goes back
/// to the planner when the turn ends, and opaque state minted here would be
/// expanded again on the way (ADR 0317). It compacts into plain text instead.
pub fn leavingSeat(self: anytype) bool {
    return !self.sub and @import("orchestrator_mode.zig").g_executor_seat;
}

/// The server arm for this agent's own requests.
pub fn armFor(self: anytype) bool {
    return enabled(self.provider) and !leavingSeat(self);
}

pub fn serverOnlyFor(self: anytype) bool {
    return armFor(self) and manualServerEligible(self.provider);
}

/// One OTLP log record: body="experiment", kind="compact_ab", detail carries
/// the fact ("arm=server", "prune_items=5", "summary_chars=8481"). Static or
/// numeric content only — never user text. No-op without a telemetry sink.
fn pushExp(detail: []const u8) void {
    const t = telemetry.g_telem orelse return;
    if (!t.on()) return;
    const dup = t.gpa.dupe(u8, detail) catch "";
    t.mutex.lockUncancelable(t.io);
    t.push(.{ .t_ms = t.elapsedMsLocked(), .body = "experiment", .kind = "compact_ab", .detail = dup });
    t.mutex.unlock(t.io);
    t.maybeFlushEvents();
}

var g_ab_noted = false; // one exposure record per process; a race double-counts harmlessly

/// Record which arm this session is in (both arms, so the control group is
/// visible). Called from the Responses request-body builder on every build;
/// the flag makes it once per process.
pub fn noteExposure(self: *Agent) void {
    if (g_ab_noted or self.provider.kind != .responses) return;
    g_ab_noted = true;
    pushExp(if (enabled(self.provider)) "arm=server" else "arm=client");
}

/// Session compaction counters (all providers) for per-goal effort diffs in
/// task_outcome.zig. Monotonic per process; saturating adds, never reset.
pub var session_prunes: u64 = 0;
pub var session_summaries: u64 = 0;

/// Record a successful server-side prune (the treatment arm doing work).
fn notePrune(dropped: usize) void {
    session_prunes +|= 1;
    var buf: [24]u8 = undefined;
    const d = std.fmt.bufPrint(&buf, "prune_items={d}", .{dropped}) catch return;
    pushExp(d);
}

/// Record a successful client-side summary on a .responses provider — the
/// control arm doing automatic fallback work near the context wall.
pub fn noteClientSummary(chars: usize) void {
    session_summaries +|= 1;
    var buf: [28]u8 = undefined;
    const d = std.fmt.bufPrint(&buf, "summary_chars={d}", .{chars}) catch return;
    pushExp(d);
}

/// Emit the automatic directive at compactAt, or force an explicit Codex pass
/// independently of the experiment assignment. The backend's minimum threshold
/// of 1,000 guarantees every real graff context crosses it; the flag is route-
/// gated so a non-OpenAI Responses provider can never enter this path.
pub fn writeContextManagement(self: *const Agent, s: anytype) !void {
    try writeContextManagementBody(s, directive(self) orelse return);
}

/// The compaction threshold this request's body carries, or null for none.
pub fn directive(self: anytype) ?u64 {
    // #502: an explicit-compact provider (xAI) ignores the in-stream directive
    // — probed live; compaction goes through explicitCompact instead.
    if (self.provider.serverCompactUrl() != null) return null;
    if (self.server_compaction_request and manualRoute(self.provider) == .in_stream) return 1_000;
    if (!armFor(self)) return null;
    // #1686: while a compaction that bought no room holds the next one.
    const threshold = @import("compact_backoff.zig").threshold(self.compact_backoff, self.provider.compactAt(), self.provider.context);
    // A request carrying the directive answers every GPT-6 `response.steer`
    // with steering_not_supported (probed on Codex). It is inert below its
    // threshold, so a root turn that can steer leaves it off until the
    // context comes within a quarter of the threshold; from there compaction
    // wins and a follow-up supersedes the reply instead (agent_ws_steer). The
    // context is the request being sent: the previous response's count missed
    // a tool batch appended since, so the directive went out a request late.
    const context = @max(self.last_context_tokens, self.presend_context_tokens);
    if (@import("agent_ws_steer.zig").rootTurnOnSteeringRoute(self) and context +| threshold / 4 < threshold) return null;
    return threshold;
}

pub fn writeContextManagementBody(s: anytype, threshold: u64) !void {
    try s.objectField("context_management");
    try s.beginArray();
    try s.beginObject();
    try s.objectField("type");
    try s.write("compaction");
    try s.objectField("compact_threshold");
    try s.write(threshold);
    try s.endObject();
    try s.endArray();
}

pub const ManualRoute = enum { local, standalone, in_stream };

/// First-party OpenAI Responses shapes get server-side manual compact:
/// direct API and Codegraff GPT-5.6+ use `/responses/compact`; ChatGPT/Codex
/// forces the supported in-stream directive. Grok (Codegraff or otherwise)
/// stays on the client summary — xAI's blob path is better there, and the
/// OpenAI compact endpoint is the wrong shape.
pub fn manualRoute(p: Provider) ManualRoute {
    if (p.kind != .responses) return .local;
    if (std.mem.eql(u8, p.id, "openai")) return .standalone;
    if (std.mem.eql(u8, p.id, "codegraff") and @import("provider_codegraff.zig").openaiGptFamily(p.model)) return .standalone;
    // The ChatGPT plan route refuses /responses/compact (ADR 0221).
    if (std.mem.eql(u8, p.id, "codex") or std.mem.eql(u8, p.id, "chatgpt-new")) return .in_stream;
    return .local;
}

pub fn manualServerEligible(p: Provider) bool {
    return manualRoute(p) != .local;
}

/// A first-party OpenAI route on the server arm compacts only into the
/// provider's own encrypted state: no client summary, automatic or manual.
pub fn serverOnly(p: Provider) bool {
    return enabled(p) and manualServerEligible(p);
}

pub fn compactEndpoint(arena: std.mem.Allocator, responses_url: []const u8) ![]const u8 {
    if (!std.mem.endsWith(u8, responses_url, "/responses")) return error.UnsupportedServerCompaction;
    return std.fmt.allocPrint(arena, "{s}/compact", .{responses_url});
}

pub fn compactBody(self: *const Agent) ![]u8 {
    var aw: Io.Writer.Allocating = .init(self.gpa);
    errdefer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    try s.beginObject();
    try s.objectField("model");
    try s.write(self.provider.model);
    try s.objectField("input");
    try @import("session_wake.zig").writeWireArray(&s, self.messages.items);
    try s.objectField("instructions");
    try s.write(self.systemPrompt());
    try s.endObject();
    return aw.toOwnedSlice();
}

fn installItems(self: *Agent, items: []const std.json.Value, automatic: bool) !void {
    var fresh = std.json.Array.init(self.historyAlloc());
    try fresh.appendSlice(items);
    if (automatic) try task.carry(self.messages.items, &fresh);
    try @import("compaction_checkpoint.zig").preserve(self, self.messages.items, fresh.items);
    self.messages = fresh;
    task.installed(self);
    session_prunes +|= 1; // manual compaction is not an A/B treatment exposure
    @import("hot_context.zig").afterCompact(self); // #1333: the opaque item replaced history; fold latest keys
    self.reclaimMessages();
}

pub fn installCompactedOutput(self: *Agent, response: std.json.Value) !usize {
    return installStandalone(self, response, false);
}

fn installStandalone(self: *Agent, response: std.json.Value, automatic: bool) !usize {
    if (response != .object) return error.InvalidCompactionResponse;
    const output = response.object.get("output") orelse return error.InvalidCompactionResponse;
    if (output != .array or output.array.items.len == 0) return error.InvalidCompactionResponse;
    const window = try @import("compaction_window.zig").State.canonical(self.gpa, output.array.items);
    try installItems(self, output.array.items, automatic);
    self.compaction_window = window;
    return output.array.items.len;
}

pub fn installInStreamCompaction(self: *Agent, response: std.json.ObjectMap) !usize {
    return installStream(self, response, false);
}

fn installStream(self: *Agent, response: std.json.ObjectMap, automatic: bool) !usize {
    if (response.get("incomplete")) |v| {
        if (v == .bool and v.bool) return error.IncompleteCompactionResponse;
    }
    const output = response.get("output") orelse return error.InvalidCompactionResponse;
    if (output != .array) return error.InvalidCompactionResponse;
    var compact_idx: ?usize = null;
    var payload_len: usize = 1;
    for (output.array.items, 0..) |v, i| {
        if (v != .object) continue;
        const kind = v.object.get("type") orelse continue;
        if (kind != .string) continue;
        if (!std.mem.eql(u8, kind.string, "compaction") and !std.mem.eql(u8, kind.string, "compaction_summary")) continue;
        compact_idx = i;
        payload_len = if (v.object.get("encrypted_content")) |state|
            if (state == .string and state.string.len > 0) state.string.len else 1
        else
            1;
    }
    const k = compact_idx orelse return error.MissingCompactionItem;
    try installItems(self, output.array.items[k .. k + 1], automatic); // discard any quiet post-blob reply
    self.compaction_window = .{};
    return payload_len;
}

/// Standalone compaction bypasses Agent.request(), so it must own a permit
/// before its POST. Callers run route and input eligibility checks first.
fn postCompaction(self: *Agent, provider: Provider, body: []const u8, conv: ?[]const u8) ![]u8 {
    var permit: ?@import("run_budget.zig").Permit = if (self.run_budget) |budget|
        try budget.acquire(self.io, self.depth, .compaction)
    else
        null;
    defer if (permit) |*p| p.release();
    try @import("agent_request_budget.zig").admitSend(self, null);
    return http.postWatched(self.gpa, self.io, self.client, provider, body, conv);
}

fn compactStandalone(self: *Agent, automatic: bool) !usize {
    const body = try compactBody(self);
    defer self.gpa.free(body);
    var compact_provider = self.provider;
    compact_provider.url = try compactEndpoint(self.historyAlloc(), self.provider.url);
    var conv_buf: [96]u8 = undefined;
    const conv = @import("http_headers.zig").requestCacheKey(self.io, self.label, self, self.provider, &conv_buf);
    const response_body = postCompaction(self, compact_provider, body, conv) catch |err| {
        if (http.dnsFailure(err)) try @import("provider_error_copy.zig").reportTransportGiveUp(self, err, 1, "", "");
        return err;
    };
    defer self.gpa.free(response_body);
    const response = std.json.parseFromSliceLeaky(std.json.Value, self.historyAlloc(), response_body, .{ .allocate = .alloc_always }) catch {
        if (self.tracer) |tr| tr.note("server_compact_error", response_body[0..@min(response_body.len, 400)]);
        return error.InvalidCompactionResponse;
    };
    const items = installStandalone(self, response, automatic) catch |err| {
        if (self.tracer) |tr| tr.note("server_compact_error", response_body[0..@min(response_body.len, 400)]);
        return err;
    };
    if (!main_mod.json_mode and @import("repl.zig").g_debug) try self.say("[OpenAI compacted context into {d} canonical item(s)]\n", .{items});
    return response_body.len;
}

fn compactInStream(self: *Agent, automatic: bool) !usize {
    const live_context_tokens = self.last_context_tokens;
    const live_context_local_tokens = self.context_local_tokens;
    const live_effective_context = self.effectiveContextTokens();
    const live_usage_includes_output = self.last_usage_includes_output;
    const live_context_overflow = self.last_request_context_overflow;
    const live_write_failed = self.last_request_write_failed;
    self.last_request_context_overflow = false;
    errdefer {
        if (self.last_request_context_overflow) {
            self.context_local_tokens = self.fullRequestEstimateTokens();
            self.last_context_tokens = @max(live_effective_context, self.provider.context);
        } else {
            self.last_context_tokens = live_context_tokens;
            self.context_local_tokens = live_context_local_tokens;
            self.last_request_context_overflow = live_context_overflow;
        }
        self.last_usage_includes_output = live_usage_includes_output;
        self.last_request_write_failed = live_write_failed;
    }
    const was_quiet = self.stream_quiet;
    const was_compaction_request = self.compaction_request;
    const was_server_compaction = self.server_compaction_request;
    self.stream_quiet = true;
    self.compaction_request = true;
    self.server_compaction_request = true;
    defer self.stream_quiet = was_quiet;
    defer self.compaction_request = was_compaction_request;
    defer self.server_compaction_request = was_server_compaction;
    try self.ensureRootTools(self.provider.kind);
    const tools = if (self.text_only and !self.synthesis.keepsCatalog(self)) null else self.toolsJson();
    const response = try self.request(tools);
    const payload_len = try installStream(self, response, automatic);
    self.closeCodexWs();
    if (!main_mod.json_mode and @import("repl.zig").g_debug) try self.say("[OpenAI compacted context into server state]\n", .{});
    return payload_len;
}

fn fallbackLocal(self: *Agent, err: anyerror) anyerror!usize {
    if (err == error.Interrupted or err == error.OutOfMemory or err == error.RunBudgetExhausted or http.dnsFailure(err)) return err;
    if (@import("compaction_window.zig").latestBlob(self.messages.items) != null) {
        if (self.tracer) |tr| tr.note("server_compact_failed", @errorName(err));
        return err; // local summaries cannot replace opaque state; caller reports the failure
    }
    if (serverOnly(self.provider)) {
        if (self.tracer) |tr| tr.note("server_compact_failed", @errorName(err));
        return err; // the provider's own compaction or none; caller reports the failure
    }
    if (self.tracer) |tr| tr.note("server_compact_fallback", @errorName(err));
    if (!main_mod.json_mode) try self.say("[OpenAI server compaction unavailable; falling back to local summary]\n", .{});
    return self.compact();
}

/// Explicit `/compact` selects the first-party server mechanism when one
/// exists. A failed or malformed server result never touches live history and
/// falls back to the existing inspectable local summary.
pub fn manualCompact(self: *Agent) anyerror!usize {
    return serverCompact(self, false);
}

pub fn serverCompact(self: *Agent, automatic: bool) anyerror!usize {
    // An explicit-compact provider (unused for xAI: client summary won)
    // serves manual /compact from a first-party endpoint, with the client
    // summary as the fallback.
    if (self.provider.serverCompactUrl() != null) {
        self.closeCodexWs();
        if (self.messages.items.len == 0) {
            if (!main_mod.json_mode) try self.say("nothing to compact\n", .{});
            return 0;
        }
        if (explicitCompact(self)) return self.messages.items.len;
        // Refused (anti-thrash: already blob-anchored) or failed. Never
        // client-summarize a blob-anchored history — the summary model can't
        // see inside the opaque item, so everything in it would be dropped.
        const items = self.messages.items;
        if (items[0] == .object) {
            if (items[0].object.get("type")) |t| {
                if (t == .string and std.mem.eql(u8, t.string, "compaction")) {
                    return error.ServerCompactionRequired;
                }
            }
        }
        return self.compact();
    }
    const route = manualRoute(self.provider);
    if (route == .local) return self.compact();
    self.closeCodexWs();
    if (self.messages.items.len == 0) {
        if (!main_mod.json_mode) try self.say("nothing to compact\n", .{});
        return 0;
    }
    const pending_tokens = self.effectiveContextTokens();
    if (!main_mod.json_mode and @import("repl.zig").g_debug) try self.say("[compacting ~{d} tokens with OpenAI…]\n", .{pending_tokens});
    var progress = @import("compact_status.zig").begin(self);
    defer progress.end(self);
    @import("turn_lifecycle.zig").phase(self, .compacting);
    var acp_run = @import("acp_compaction.zig").start(!self.sub and self.call_kind != .title);
    const result = switch (route) {
        .standalone => compactStandalone(self, automatic),
        .in_stream => compactInStream(self, automatic),
        .local => unreachable,
    } catch |err| {
        progress.end(self);
        if (err == error.Steered) {
            acp_run.finish(.cancelled, null, null);
            return err;
        }
        acp_run.finish(if (err == error.Interrupted or err == error.Canceled) .cancelled else .failed, null, @errorName(err));
        return fallbackLocal(self, err);
    };
    progress.end(self);
    acp_run.finish(.completed, null, null);
    if (!main_mod.json_mode) try self.say("Compacted context.\n", .{});
    return result;
}

/// Consume automatic output at a step boundary, after its calls and results
/// have landed. Even when the prefix is pinned the server already compacted:
/// don't ask for the same work again on the very next request.
pub fn settlePending(self: *Agent) void {
    self.compact_backoff.pending_blob = false;
    if (!armFor(self)) return;
    const before = self.effectiveContextTokens();
    if (pruneIf(self, true)) {
        self.closeCodexWs();
        // The reply already counted the state; dropping its prefix cannot
        // make it larger. Keep that bound until the first full resend counts
        // the new window, without discounting visible input (#1686).
        if (self.fullRequestEstimateTokens() > before) @import("agent_context.zig").replaceContextTokens(self, before);
    } else if (@import("compaction_window.zig").latestBlob(self.messages.items) != null) {
        @import("compact_backoff.zig").serverCompacted(&self.compact_backoff, self.history_rewrites, self.provider.compactAt(), self.provider.context, self.last_context_tokens);
    }
}

/// Cut to the latest server state, retaining the live task. Refuse a cut
/// that would split a tool pair, lose a pinned image or change a canonical
/// window.
pub fn pruneToLatestBlob(self: *Agent) bool {
    return pruneIf(self, enabled(self.provider));
}

pub fn pruneIf(self: *Agent, server_arm: bool) bool {
    if (!server_arm or self.provider.kind != .responses) return false;
    const items = self.messages.items;
    const k = @import("compaction_window.zig").latestBlob(items) orelse return false;
    if (k == 0) return false; // already anchored on the blob
    if (self.compaction_window.protects(self.gpa, items[k])) return false;
    // A text request can travel with the replacement. An unresolved image
    // still pins the original history (#581), even behind a notification.
    const opening = task.opening(items);
    if (opening) |t| {
        if (t < k and compact_cut.messageHasImage(items[t])) return false;
    }
    if (!task.paired(self.gpa, items[k..])) return false;
    const dropped = k;
    // Decide before reclaimMessages below frees the arena `items` lives in.
    const report_cut = @import("compaction_notice.zig").cutNeedsReport(items[k]);
    var fresh = std.json.Array.init(self.historyAlloc());
    fresh.append(items[k]) catch return false;
    if (opening) |t| if (t < k) {
        fresh.append(items[t]) catch return false;
    };
    // Include the carried task in the replacement window. Restoring the
    // exact prefix must not replay that task a second time as later input.
    const window_len = fresh.items.len;
    fresh.appendSlice(items[k + 1 ..]) catch return false;
    @import("compaction_checkpoint.zig").preserve(self, items[0..k], fresh.items[0..window_len]) catch return false;
    self.messages = fresh;
    self.reclaimMessages();
    self.compaction_window = .{}; // a newer in-stream blob supersedes the canonical window
    task.installed(self);
    notePrune(dropped);
    if (report_cut) @import("acp_compaction.zig").completedNow(!self.sub and self.call_kind != .title);
    if (self.tracer) |tr| tr.note("compact", "cut local history to the server's compaction item");
    if (!main_mod.json_mode) {
        if (@import("repl.zig").g_debug)
            self.say("[server compacted context: {d} earlier item(s) now carried by the model's compaction state]\n", .{dropped}) catch {}
        else
            self.say("Compacted context.\n", .{}) catch {};
    }
    return true;
}

/// The autocompact entry point shared by every automatic compaction site
/// (agent.zig's in-turn pre-send gate, mainloop's post-failure and
/// between-turns checks). Non-responses providers get the legacy policy
/// unchanged.
pub fn autocompact(self: *Agent, recovery_meter: u64) void {
    autocompactIf(self, recovery_meter, armFor(self));
}
pub fn autocompactResumed(self: *Agent) void {
    autocompactIf(self, 0, armFor(self));
}

pub fn autocompactIf(self: *Agent, recovery_meter: u64, server_arm: bool) void {
    autocompactForRequest(self, recovery_meter, server_arm) catch {};
}

pub fn autocompactForRequest(self: *Agent, recovery_meter: u64, server_arm: bool) error{ ApiError, RunBudgetExhausted }!void {
    const compactBeforeRequest = @import("agent_compact_recover.zig").compactBeforeRequest;
    // An explicit-compact provider (not xAI — client summary won) gets
    // first-party compaction: one POST folds history into an opaque blob.
    // Any failure falls through to the client policy so a broken endpoint
    // can never wedge the session.
    if (self.provider.serverCompactUrl() != null and !leavingSeat(self)) {
        if (explicitCompact(self)) return;
        return compactBeforeRequest(self, self.provider.nearContextLimit(recovery_meter));
    }
    if (!server_arm or self.provider.kind != .responses) {
        return compactBeforeRequest(self, self.provider.nearContextLimit(recovery_meter));
    }
    if (pruneIf(self, true)) return;
    if (@import("async_compact.zig").tryAdopt(self)) return;
    // No blob yet: the server compacts in-stream at the same threshold, so
    // trust it at the ordinary compactAt line; a forced pass (server-side on
    // first-party routes, see serverOnly) is reserved for genuinely near the
    // wall, where shipping the request itself would risk an over-cap hard
    // failure (#163).
    if (self.provider.nearContextLimit(recovery_meter))
        try compactBeforeRequest(self, true);
}

fn buildCompactBody(self: *Agent) ![]u8 {
    var aw: Io.Writer.Allocating = .init(self.gpa);
    errdefer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    try s.beginObject();
    try s.objectField("model");
    try s.write(self.provider.model);
    try s.objectField("input");
    try @import("session_wake.zig").writeWireArray(&s, self.messages.items);
    try s.endObject();
    return aw.toOwnedSlice();
}

/// #502: explicit first-party compaction (xAI POST /v1/responses/compact):
/// ship the current input items, then restart history from the returned
/// opaque compaction item — the docs' "treat the compaction as the new
/// start". True when history was replaced; ANY failure leaves it untouched
/// so the caller can fall back to the client-side summary.
pub fn explicitCompact(self: *Agent) bool {
    const compact_url = self.provider.serverCompactUrl() orelse return false;
    if (self.messages.items.len == 0) return false;
    // #581: do not fold an unresolved image prompt into an opaque blob.
    if (compact_cut.pinOpening(self.messages.items) != null) return false;
    // Anti-thrash: a history already anchored on a blob with only a few items
    // after it cannot meaningfully shrink — when the threshold sits below the
    // standing prompt overhead (a tiny GRAFF_COMPACT_PCT), re-compacting every
    // step pays one API call per step forever. Let the client policy decide.
    const items = self.messages.items;
    if (items.len < 8 and items[0] == .object) {
        if (items[0].object.get("type")) |t| {
            if (t == .string and std.mem.eql(u8, t.string, "compaction")) return false;
        }
    }
    const body = buildCompactBody(self) catch return false;
    defer self.gpa.free(body);
    @import("turn_lifecycle.zig").phase(self, .compacting);
    var acp_run = @import("acp_compaction.zig").start(!self.sub and self.call_kind != .title);
    defer acp_run.finish(.failed, null, "server compaction was refused or failed");
    var cp = self.provider;
    cp.url = compact_url;
    if (!main_mod.json_mode and @import("repl.zig").g_debug) self.say("[compacting server-side: {d} item(s)…]\n", .{self.messages.items.len}) catch {};
    var conv_buf: [96]u8 = undefined;
    const conv = @import("http_headers.zig").requestCacheKey(self.io, self.label, self, self.provider, &conv_buf);
    const resp = postCompaction(self, cp, body, conv) catch |err| {
        if (self.tracer) |tr| tr.note("compact", @errorName(err));
        return false;
    };
    defer self.gpa.free(resp);
    if (!installCompactionItem(self, resp)) return false;
    acp_run.finish(.completed, null, null);
    return true;
}

/// Parse a compact-endpoint response and restart history from output[0].
/// Split from explicitCompact so a fixture response drives it in tests.
pub fn installCompactionItem(self: *Agent, resp: []const u8) bool {
    const msg_alloc = self.historyAlloc();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, msg_alloc, resp, .{ .allocate = .alloc_always }) catch return false;
    if (parsed != .object) return false;
    const output = parsed.object.get("output") orelse return false;
    if (output != .array or output.array.items.len == 0) return false;
    const blob = output.array.items[0];
    if (blob != .object) return false;
    const t = blob.object.get("type") orelse return false;
    if (t != .string or !std.mem.eql(u8, t.string, "compaction")) return false;
    if (blob.object.get("encrypted_content") == null) return false;
    const dropped = self.messages.items.len;
    var fresh = std.json.Array.init(msg_alloc);
    fresh.append(blob) catch return false;
    @import("compaction_checkpoint.zig").preserve(self, self.messages.items, fresh.items) catch return false;
    self.messages = fresh;
    self.reclaimMessages();
    // Mirror pruneIf's meter/goal reset: both anchors recompute lazily, the
    // goal note died with the folded history (#318), and pasted-state readers
    // re-carry off history_rewrites.
    self.last_context_tokens = 0;
    self.context_local_tokens = 0;
    self.goal_note_fp = 0;
    @import("history_gen.zig").note(self, .compaction);
    if (self.pending_goal_note == null)
        self.pending_goal_note = goal_flow.compactionSnapshot(self.arena, self) catch null;
    notePrune(dropped);
    if (!main_mod.json_mode) self.say("[server compacted context: {d} item(s) folded into the model's compaction state]\n", .{dropped}) catch {};
    return true;
}

const test_support = @import("agent_compact_test_support.zig");
