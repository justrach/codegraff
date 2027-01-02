//! `graff changelog` (ADR 0364). Add each release without dropping older notes.
pub const changelog_text =
    \\What's new
    \\──────────
    \\0.302.74.131
    \\  • Treat 403 coding_plan_client_required as a terminal Coding Plan refusal: Coding Plan requests now require interactive sign-in, stop after one request with no retry or provider fallback, explain no credits were spent, and point to graff login or CodeGraff app sign-in (#2078).
    \\  • Send the versioned User-Agent (graff/<version>) on gateway WebSocket, catalog, auxiliary, and device-login requests (#2078).
    \\0.302.74.130
    \\  • Add request-scoped Nib working guidance, default low effort, xhigh clamping, and lean -p prose handling for nib-0.1 and nib-small-0.1 (#2076).
    \\  • Add graff climb, ACP graff/climb, and @codegraff/sdk/climb for isolated multi-agent hill-climb runs, clean-base held-out verification, resumable budgets, headless replay, and redacted publish-gated export previews (#2075).
    \\  • Fix ChatGPT sign-out account switching while preserving expired same-account reauth, sync live ACP account state, and add /logout and graff/logout (#2074); align mcp list with mcp status (#2064); bound skipped-prewarm companion startup (#2062).
    \\0.302.74.129
    \\  • Add nib-0.1 and nib-small-0.1 to the built-in Codegraff gateway catalog with 262k context, reasoning support, gateway rates ($0.375/$1.25/$0.0375 and $0.1875/$0.625/$0.01875 per 1M), and refreshed SDK outputs.
    \\0.302.74.127
    \\  • Run bundled Fire utilities (fgrep, ffd, fdu, fjq, fawk) natively inside rlm with zero extra top-level schemas, stdin variable piping, multi-extension glob_ext/dir scoping, and fire_pipe fallback under --no-rlm/--old; install and update firelang and codedb via install scripts and graff update.
    \\  • Fix rlm len() line counts, ffd/fgrep arg handling, mixed positional+keyword args, Python booleans, and speculated read_file ownership. Exclude .graff state dirs on macOS, reap MCP/web_qa process groups, and refresh SDKs.
    \\0.302.74.123
    \\  • Add opt-in root-only background compaction (--async-compact) preserving prompt caches across providers, and deliver mid-session MCP tool/namespace and skill updates as cache-friendly context deltas (plus opt-in compact/pathless skill modes).
    \\0.302.74.122
    \\  • Faster real-HOME startup and MCP cold starts. Replace always-on peer messaging with opt-in --agent-board. Keep read-only Fire tools (fgrep, ffd, fdu, fjq) available and auto-approved in plan mode, --lean, subagents, and inherited verified bundles.
    \\0.302.74.121
    \\  • See how to choose personal or organization billing at sign-in and switch accounts if you run out of credits.
    \\0.302.74.120
    \\  • Run graff benchmark to measure startup and scripted tasks offline. See when to use Fire tools directly.
    \\0.302.74.119
    \\  • Read a range of lines in RLM scripts and see the expected syntax for incomplete ranges.
    \\0.302.74.118
    \\  • Wait less for slow MCP servers. Retry keyed ACP v2 prompts without repeating a turn. Update Fire tools and report empty fgrep searches as normal results.
    \\0.302.74.117
    \\  • Close a gap in the read-only command check. Run commands in bash on Linux and stop leftover background jobs. Name missing root certificates.
    \\0.302.74.116
    \\  • Workers render and check the web pages they build, on Linux containers too. Add Opus 5.6 and Sonnet 5.6. Restore issue-reporting rules and retry notices.
    \\0.302.74.115
    \\  • Use the full 500k window on supported subscriptions. Keep the active request and loaded tools across compaction without repeated retries.
    \\0.302.74.114
    \\  • Call fgrep, ffd, fdu, fjq and fawk directly with literal arguments and the usual shell approvals.
    \\0.302.74.113
    \\  • Use bundled Fire utilities across six platforms. See HTTP status and phase on failed MCP logins.
    \\0.302.74.112
    \\  • See credit usage in /cost, set --credit-budget USD and confirm metered fallback after a credit limit.
    \\0.302.74.111
    \\  • Inspect grouped reads, worker progress and context headroom. See the eval state after edits.
    \\0.302.74.110
    \\  • Keep distinct reads across worktrees. Inspect request settings offline with graff doctor --compat.
    \\  • Refuse malformed calls and carry failed checks across format changes.
    \\0.302.74.109
    \\  • Recheck --eval evidence, stop alternating failures and start ready workers sooner.
    \\  • Fold duplicate excerpts under pressure. Inspect interrupted work with graff recover FILE.
    \\0.302.74.108
    \\  • Coordinate write scopes, pause live turns and inspect execution journals with graff replay.
    \\0.302.74.107
    \\  • Tell a stalled turn from a quiet tool, a retry delay or an approval request.
    \\  • Keep recent corrections through compaction and save summaries even on immediate exit.
    \\  • Use /checkpoint on to track tool outcomes and /checkpoint to review interrupted work.
    \\0.302.74.106
    \\  • Follow-ups during backoff now join the scheduled retry. Fast commands can finish after approval.
    \\  • ACP clients can opt into live turn progress, message IDs and durable delivery receipts.
    \\  • Inspect interrupted work after a restart without automatically replaying it.
    \\0.302.74.105
    \\  • Follow-ups can redirect quiet replies and interrupt automatic compaction when there's room.
    \\  • ACP keeps accepted messages across cancellation and reload, including at the end of a reply.
    \\  • Recover from HTTP/2 upload resets within the retry budget and identify DNS failures in saved turns.
    \\0.302.74.104
    \\  • Writable subagents can batch edits and checks without sharing bindings across workers.
    \\  • Select native calls, ordered batches or first-read hints with GRAFF_WORKER_POLICY.
    \\
    \\0.302.74.103
    \\  • Add GPT-6.3 Astra to OpenAI and the ChatGPT plan, preserve it when an account model list omits it, and make it the new sign-in default.
    \\  • Include published API prices while respecting the plan's existing context limits.
    \\
    \\0.302.74.101
    \\  • Keep `qwen4-coding` deferred tool loads in the wire `tools` array (preserving `additional_tools` on cached `qwen4-35b-a3b`) and keep Qwen4 subagents local on `qwen4-35b-a3b` (ADR 0404).
    \\
    \\0.302.74.100
    \\  • Qwen4 gateway wire, effort, cache, bare routing, and `qwen4-35b-a3b` worker/orchestrator policy (ADR 0404).
    \\  • Root prompt is sent trimmed by default (#2030); idle worktrees sweep build caches and share one Zig cache (#2026).
    \\  • `python_repl` `view_image`, ACP tool image streaming, `web_qa`, and `/model` image preservation (#2028, #2025).
    \\  • ACP defers `attempt_completion` while a finite turn shell job is pending; Responses keeps stall history (#2031, #2032).
    \\
    \\
++ @import("cli_changelog_archive.zig").text;
