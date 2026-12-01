//! How a subagent run failed, and what the parent reads when it did. Split
//! from subagent_run.zig (600-line cap); re-exported there.

const std = @import("std");
const Allocator = std.mem.Allocator;
const util = @import("util.zig");
const ToolOutput = @import("tools.zig").ToolOutput;
const subagent_retry = @import("subagent_retry.zig");

pub const FailKind = enum {
    quota,
    transport,
    model,
    invalid,
    auth,
    /// The shared model-call pool is dry (run_budget.RunBudgetExhausted).
    /// Distinct from `quota`, which is the PROVIDER refusing: this one is the
    /// harness's own ceiling, it is GLOBAL to the run, and no amount of
    /// waiting or retrying changes it — the next attempt is refused before it
    /// reaches the network, and is still charged for trying.
    budget_exhausted,
    cancelled,
    synthesis_limit,
    unknown,

    pub fn label(self: FailKind) []const u8 {
        return switch (self) {
            .quota => "quota/rate-limit",
            .transport => "transport",
            .model => "model-availability",
            .invalid => "invalid-arguments",
            .auth => "auth",
            .budget_exhausted => "model-call-budget",
            .cancelled => "cancelled",
            .synthesis_limit => "synthesis-limit",
            .unknown => "unknown",
        };
    }

    pub fn retrySafe(self: FailKind) bool {
        return switch (self) {
            .quota, .transport, .unknown => true,
            .model, .invalid, .auth, .budget_exhausted, .cancelled, .synthesis_limit => false,
        };
    }
};

/// The marker a budget-exhausted failure carries, so a workflow retry pass can
/// tell it apart from any other unretryable failure and abort the WHOLE pass
/// rather than skipping one task. Matches agent_request.zig's message text.
pub const budget_exhausted_marker = "model-call budget exhausted";

/// Did this failure come from the shared pool running dry? Read by the
/// workflow retry sites: the first one of these ends the pass, because every
/// sibling retry would be refused identically and each refusal still costs.
pub fn isBudgetExhausted(text: []const u8) bool {
    return util.indexOfIgnoreCase(text, budget_exhausted_marker) != null;
}

fn containsAnyCI(hay: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (util.indexOfIgnoreCase(hay, n) != null) return true;
    return false;
}

pub fn classifyFailure(err: anyerror, detail: ?[]const u8) FailKind {
    switch (err) {
        error.Interrupted, error.Canceled => return .cancelled,
        error.WorkflowSynthesisLimit => return .synthesis_limit,
        error.StreamStalled, error.StreamDropped => return .transport,
        else => {},
    }
    if (err == error.RunBudgetExhausted) return .budget_exhausted;
    const msg = detail orelse return .unknown;
    // Before every other arm, including the 5xx one: the harness's OWN pool
    // running dry says "budget" and "exhausted", and the words in that message
    // ("quota"-adjacent, and it names a limit) would otherwise classify it as
    // a provider rate limit and earn it a retry that cannot possibly succeed.
    if (isBudgetExhausted(msg)) return .budget_exhausted;
    if (containsAnyCI(msg, &.{ "model_unavailable", "model_not_found" })) return .model;
    // 5xx before everything: a server-side outage is the most common transient
    // failure there is, and "503 Service Unavailable" used to fall through to
    // the .model arm on the bare word "unavailable". That was harmless while
    // this classifier was advisory prose; once failureAllowsRetry made it
    // control flow it meant a whole fan-out stopped retrying an outage.
    if (containsAnyCI(msg, &.{ "500", "502", "503", "504", "service unavailable", "temporarily unavailable", "bad gateway", "gateway timeout", "internal server error", "overloaded_error" })) return .transport;
    if (containsAnyCI(msg, &.{ "network error", "stream stalled", "stream dropped", "timed out", "connection reset", "connection closed" })) return .transport;
    if (containsAnyCI(msg, &.{ "rate limit", "rate_limit", "quota", "429", "overloaded", "out of credits", "credits", "billing", "too many requests" })) return .quota;
    if (containsAnyCI(msg, &.{ "api key", "unauthorized", "expired", "authentication", "invalid_api_key", "401", "sign-in was rejected" })) return .auth;
    // "unavailable" must stay qualified: bare, it swallows every 5xx above.
    if (containsAnyCI(msg, &.{ "does not exist", "not found", "no such model", "decommission", "no longer", "model_not_found", "model unavailable", "model is unavailable", "404" })) return .model;
    if (containsAnyCI(msg, &.{ "context length", "context window", "invalid", "unsupported", "not supported", "must be", "too long", "400", "parameter", "max_tokens", "bad request", "cyber_policy", "cybersecurity", "policy_violation", "content_policy", "request_rejected", "compaction state was rejected", "assistant message prefill", "conversation must end with a user message" })) return .invalid;
    return .unknown;
}

/// Advisory text appended to a subagentFailure message when the classified
/// cause is transient (quota/transport/unknown) — the model sees this exact
/// string, and failureAllowsRetry below keys off it, so keep them in sync.
pub const retry_ok_note = "retry is likely safe — re-run the same task (after a short backoff for quota/transport)";
/// Advisory text appended when the cause is NOT transient (model/invalid/
/// auth) — retrying would just double the cost of a broken run for zero
/// chance of success. failureAllowsRetry keys off this exact string.
pub const retry_unsafe_note = "retry is NOT safe as-is — fix the cause first (switch model, correct arguments, or re-auth)";

/// The one text the parent reads when a worker dies. `attempts` is how many
/// asks this worker actually made (subagent_retry's bounded ladder), and it is
/// in the string on purpose: "failed before producing a report" left the
/// parent unable to tell a worker that was never really tried from one that
/// was tried three times and refused every time. Naming the count is the
/// honesty half of adding a retry at all.
///
/// It rides in the CLASS bracket, after the cause, not in the prefix. The
/// prefix is scarce: workflow.zig head-slices this text at fail_excerpt_cap
/// (200 chars) precisely because the cause sits immediately behind
/// "…failed before producing a report: ", so every character spent before the
/// colon is a character of real provider error deleted from the next phase's
/// {{prev}}. "failed after 3 attempts before producing a report:" cost ~17 of
/// them; this ordering keeps the count and the prefix.
pub fn subagentFailure(gpa: Allocator, sub_id: []const u8, err: anyerror, detail: ?[]const u8, attempts: u8) ToolOutput {
    const kind = classifyFailure(err, detail);
    const cause = @import("subagent_reason.zig").cause(kind, err, detail); // the same cause a terminal ACP frame names (ADR 0358)
    const retry = switch (kind) {
        .cancelled, .synthesis_limit => "retry is NOT safe as-is — the worker stopped; use the completed evidence without restarting it",
        else => if (kind.retrySafe()) retry_ok_note else retry_unsafe_note,
    };
    const text = std.fmt.allocPrint(
        gpa,
        "subagent {s} failed before producing a report: {s} [{s} failure, {d} {s}]. {s}",
        .{ sub_id, cause, kind.label(), attempts, subagent_retry.attemptsWord(attempts), retry },
    ) catch return .{ .is_error = true };
    return .{ .text = text, .is_error = true, .cancelled = kind == .cancelled };
}

/// Whether a workflow retry site should re-run a failed task. Failures that
/// went through subagentFailure carry retry_unsafe_note when the harness's
/// own classification (FailKind.retrySafe) already ruled retrying out — auth
/// or an invalid/unavailable model — so retrying the whole phase would only
/// double the cost of a broken run for zero chance of success. Any failure
/// text that did NOT come from subagentFailure (an empty report, an
/// isolation-setup failure) carries no marker and keeps retrying, since those
/// are exactly the transient cases retry exists for.
pub fn failureAllowsRetry(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "retry is NOT safe as-is") == null;
}
