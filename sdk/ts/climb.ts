// TypeScript SDK surface for isolated multi-agent hill-climb runs (#2075).
// Reads and writes the exact same `.graff/climb/<run-id>/` schema
// (`codegraff.climb.v1`) as `graff climb` and ACP `graff/climb`.

import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

export const CLIMB_SCHEMA = "codegraff.climb.v1";

export type MetricDirection = "minimize" | "maximize";
export type RunStatus = "running" | "paused" | "completed" | "failed";
export type AttemptOutcome =
  | "accepted"
  | "rejected_allowed_paths"
  | "rejected_scorer_tamper"
  | "rejected_deleted_assertion"
  | "rejected_regression"
  | "rejected_held_out"
  | "rejected_timeout"
  | "rejected_worse_metric"
  | "failed_checks"
  | "skipped"
  | "cancelled";

export interface ClimbTaskSpec {
  id: string;
  title: string;
  base_sha: string;
  setup_cmd?: string | null;
  allowed_paths?: string[];
  checks: string[];
  held_out_checks?: string[];
  scorer_paths?: string[];
  metric_cmd?: string | null;
  metric_direction?: MetricDirection;
  seeds?: string[];
  baseline_repeats?: number;
  check_timeout_ms?: number;
  plateau_limit?: number;
  reproducer_file?: string | null;
}

export interface ClimbSharedBudget {
  max_attempts: number;
  max_calls: number;
  max_tokens: number;
  max_wall_ms: number;
  spent_attempts: number;
  spent_calls: number;
  spent_tokens: number;
  spent_wall_ms: number;
}

export interface ClimbAgentSummary {
  agent_id: string;
  hypothesis: string;
  branch: string;
  worktree_path: string;
  isolation_mode: string;
  attempts_run: number;
  accepted_attempts: number;
  rejected_attempts: number;
  passing_checks: number;
  failing_checks: number;
  skipped_checks: number;
  baseline_metric?: number | null;
  current_metric?: number | null;
  metric_variance?: number | null;
  duration_ms: number;
  calls_used: number;
  tokens_used: number;
  latest_diff: string;
  verified_sha: string;
  patch_rel_path?: string | null;
  stop_reason: string;
  finished: boolean;
}

export interface ClimbAttemptRecord {
  agent_id: string;
  attempt_index: number;
  hypothesis: string;
  branch: string;
  worktree_path: string;
  isolation_mode: string;
  latest_diff: string;
  passing_checks: number;
  failing_checks: number;
  skipped_checks: number;
  held_out_passed: boolean;
  baseline_metric?: number | null;
  current_metric?: number | null;
  metric_variance?: number | null;
  duration_ms: number;
  calls_used: number;
  tokens_used: number;
  outcome: AttemptOutcome;
  stop_reason: string;
  reproducer_rel_path?: string | null;
  verified_sha: string;
  detail: string;
}

export interface ClimbRunManifest {
  schema: string;
  run_id: string;
  repo_root: string;
  task: ClimbTaskSpec;
  budget: ClimbSharedBudget;
  baseline: {
    passing: number;
    failing: number;
    skipped: number;
    repeats: number;
    intermittent_failures: number;
    metric?: number | null;
    variance?: number | null;
    observed_failure: string;
    reproduced_on_base: boolean;
  };
  isolation_mode: string;
  isolation_note: string;
  status: RunStatus;
  stop_reason: string;
  winner_agent_id?: string | null;
  winner_patch_rel_path?: string | null;
  smallest_reproducer_path?: string | null;
  failure_fingerprint: string;
  summaries: ClimbAgentSummary[];
}

export interface ClimbRunView {
  manifest: ClimbRunManifest;
  history: ClimbAttemptRecord[];
}

export interface ClimbExportPreview {
  run_id: string;
  mode: "issue" | "draft-pr";
  title: string;
  body_markdown: string;
  fingerprint: string;
  duplicate_of: string | null;
  remote_written: boolean;
  replay_command: string;
}

function climbDir(repoRoot: string, runId: string): string {
  return join(repoRoot, ".graff", "climb", runId);
}

/** Redact tokens, env secrets, and local home directories (mirrors `src/climb_export.zig`). */
export function redactClimbText(input: string): string {
  return input
    .replace(/(?:cg_sk_|sk-|ghp_|github_pat_|xai-|glpat-)[A-Za-z0-9_.-]+/g, "[REDACTED]")
    .replace(/\b(GH_TOKEN|GITHUB_TOKEN|API_KEY|SECRET|ACCESS_TOKEN)=[^\s"']+/g, "$1=[REDACTED]")
    .replace(/\/(?:Users|home)\/[^/\s"']+\/?/g, "<home>/");
}

export function climbFailureFingerprint(checkCmd: string, rawFailure: string): string {
  const first = redactClimbText(rawFailure).trim().slice(0, 240);
  return createHash("sha256").update(`${checkCmd}\n${first}`).digest("hex").slice(0, 16);
}

export function listClimbRuns(repoRoot: string): string[] {
  const root = join(repoRoot, ".graff", "climb");
  if (!existsSync(root)) return [];
  return readdirSync(root, { withFileTypes: true })
    .filter((d) => d.isDirectory() && existsSync(join(root, d.name, "manifest.json")))
    .map((d) => d.name)
    .sort()
    .reverse();
}

export function readClimbHistory(repoRoot: string, runId: string): ClimbRunView {
  const dir = climbDir(repoRoot, runId);
  const manifest = JSON.parse(readFileSync(join(dir, "manifest.json"), "utf8")) as ClimbRunManifest;
  const histPath = join(dir, "history.jsonl");
  const history: ClimbAttemptRecord[] = existsSync(histPath)
    ? readFileSync(histPath, "utf8")
        .split("\n")
        .map((line) => line.trim())
        .filter(Boolean)
        .map((line) => JSON.parse(line) as ClimbAttemptRecord)
    : [];
  return { manifest, history };
}

export function previewClimbGitHubExport(repoRoot: string, runId: string, testOnly = false): ClimbExportPreview {
  const { manifest } = readClimbHistory(repoRoot, runId);
  const primaryCmd = manifest.task.checks[0] ?? "";
  const fingerprint = climbFailureFingerprint(primaryCmd, manifest.baseline.observed_failure);
  const fpPath = join(repoRoot, ".graff", "climb", "exported-fingerprints.json");
  let duplicateOf: string | null = null;
  if (existsSync(fpPath)) {
    const existing = JSON.parse(readFileSync(fpPath, "utf8")) as Array<{ fingerprint: string; run_id: string }>;
    const hit = existing.find((e) => e.fingerprint === fingerprint && e.run_id !== runId);
    if (hit) duplicateOf = hit.run_id;
  }
  const hasFix = !testOnly && Boolean(manifest.winner_agent_id);
  const mode = hasFix ? "draft-pr" : "issue";
  const replayCommand = `graff climb replay ${runId}`;
  const redactedObs = redactClimbText(manifest.baseline.observed_failure);
  const fixtureText = manifest.smallest_reproducer_path
    ? redactClimbText(readFileSync(join(climbDir(repoRoot, runId), manifest.smallest_reproducer_path), "utf8"))
    : "";
  const lines = [
    "## Reproducer summary",
    "",
    `- Task: ${manifest.task.title}`,
    `- Base SHA: \`${manifest.task.base_sha}\``,
    `- Fingerprint: \`${fingerprint}\``,
    ...(duplicateOf ? [`- Duplicate of run: \`${duplicateOf}\``] : []),
    `- Replay: \`${replayCommand}\``,
    `- Isolation: \`${manifest.isolation_mode}\` (${manifest.isolation_note})`,
    `- Stop reason: \`${manifest.stop_reason}\``,
    "",
    "## Expected vs observed",
    "",
    `- Expected: checks pass (0 failing)`,
    `- Observed on base: ${manifest.baseline.passing} passing, ${manifest.baseline.failing} failing, ${manifest.baseline.skipped} skipped`,
    "",
    "```",
    redactedObs,
    "```",
    ...(fixtureText ? ["", "## Minimized fixture", "", "```", fixtureText, "```"] : []),
  ];
  return {
    run_id: runId,
    mode,
    title: `Reproducer: ${manifest.task.title} [${fingerprint}]`,
    body_markdown: lines.join("\n"),
    fingerprint,
    duplicate_of: duplicateOf,
    remote_written: false,
    replay_command: replayCommand,
  };
}

export interface HillClimbAttemptInput {
  agentId: string;
  hypothesis: string;
  branch: string;
  worktreePath: string;
  isolationMode: string;
  outcome: AttemptOutcome;
  passingChecks: number;
  failingChecks: number;
  skippedChecks: number;
  heldOutPassed: boolean;
  durationMs: number;
  tokensUsed?: number;
  latestDiff?: string;
  verifiedSha?: string;
  stopReason?: string;
  detail?: string;
}

/** Coordinator writing the shared `.graff/climb/<run-id>/` ledger for TS callers. */
export class HillClimbCoordinator {
  readonly repoRoot: string;
  readonly runId: string;
  private manifest: ClimbRunManifest;

  constructor(repoRoot: string, runId: string, task: ClimbTaskSpec, budget: Partial<ClimbSharedBudget> = {}) {
    this.repoRoot = repoRoot;
    this.runId = runId;
    const dir = climbDir(repoRoot, runId);
    mkdirSync(join(dir, "reproducers"), { recursive: true });
    mkdirSync(join(dir, "patches"), { recursive: true });
    const manifestPath = join(dir, "manifest.json");
    if (existsSync(manifestPath)) {
      this.manifest = JSON.parse(readFileSync(manifestPath, "utf8")) as ClimbRunManifest;
    } else {
      this.manifest = {
        schema: CLIMB_SCHEMA,
        run_id: runId,
        repo_root: repoRoot,
        task,
        budget: {
          max_attempts: budget.max_attempts ?? 10,
          max_calls: budget.max_calls ?? 100,
          max_tokens: budget.max_tokens ?? 1_000_000,
          max_wall_ms: budget.max_wall_ms ?? 600_000,
          spent_attempts: 0,
          spent_calls: 0,
          spent_tokens: 0,
          spent_wall_ms: 0,
        },
        baseline: {
          passing: 0,
          failing: 0,
          skipped: 0,
          repeats: 1,
          intermittent_failures: 0,
          observed_failure: "",
          reproduced_on_base: false,
        },
        isolation_mode: "worktree_only",
        isolation_note: "SDK-recorded run manifest",
        status: "running",
        stop_reason: "",
        winner_agent_id: null,
        winner_patch_rel_path: null,
        smallest_reproducer_path: null,
        failure_fingerprint: "",
        summaries: [],
      };
      this.save();
    }
  }

  private save(): void {
    const dir = climbDir(this.repoRoot, this.runId);
    writeFileSync(join(dir, "manifest.json"), JSON.stringify(this.manifest, null, 2) + "\n");
    writeFileSync(join(dir, "summary.json"), JSON.stringify(this.manifest.summaries, null, 2) + "\n");
  }

  recordAttempt(input: ClimbAttemptRecordInput): boolean {
    const b = this.manifest.budget;
    if (b.spent_attempts >= b.max_attempts || b.spent_calls >= b.max_calls) {
      this.manifest.stop_reason = "budget_exhausted";
      this.save();
      return false;
    }
    let summary = this.manifest.summaries.find((s) => s.agent_id === input.agentId);
    if (!summary) {
      summary = {
        agent_id: input.agentId,
        hypothesis: input.hypothesis,
        branch: input.branch,
        worktree_path: input.worktreePath,
        isolation_mode: input.isolationMode,
        attempts_run: 0,
        accepted_attempts: 0,
        rejected_attempts: 0,
        passing_checks: 0,
        failing_checks: 0,
        skipped_checks: 0,
        duration_ms: 0,
        calls_used: 0,
        tokens_used: 0,
        latest_diff: "",
        verified_sha: this.manifest.task.base_sha,
        stop_reason: "",
        finished: false,
      };
      this.manifest.summaries.push(summary);
    }
    const rec: ClimbAttemptRecord = {
      agent_id: input.agentId,
      attempt_index: summary.attempts_run,
      hypothesis: input.hypothesis,
      branch: input.branch,
      worktree_path: input.worktreePath,
      isolation_mode: input.isolationMode,
      latest_diff: input.latestDiff ?? "",
      passing_checks: input.passingChecks,
      failing_checks: input.failingChecks,
      skipped_checks: input.skippedChecks,
      held_out_passed: input.heldOutPassed,
      duration_ms: input.durationMs,
      calls_used: 1,
      tokens_used: input.tokensUsed ?? 0,
      outcome: input.outcome,
      stop_reason: input.stopReason ?? "",
      verified_sha: input.verifiedSha ?? summary.verified_sha,
      detail: input.detail ?? "",
    };
    b.spent_attempts += 1;
    b.spent_calls += 1;
    b.spent_tokens += rec.tokens_used;
    b.spent_wall_ms += rec.duration_ms;
    summary.attempts_run += 1;
    if (rec.outcome === "accepted") {
      summary.accepted_attempts += 1;
      summary.verified_sha = rec.verified_sha;
    } else {
      summary.rejected_attempts += 1;
    }
    summary.passing_checks = rec.passing_checks;
    summary.failing_checks = rec.failing_checks;
    summary.skipped_checks = rec.skipped_checks;
    summary.duration_ms += rec.duration_ms;
    summary.calls_used += 1;
    summary.tokens_used += rec.tokens_used;
    summary.latest_diff = rec.latest_diff;
    summary.stop_reason = rec.stop_reason;
    appendFileSync(join(climbDir(this.repoRoot, this.runId), "history.jsonl"), JSON.stringify(rec) + "\n");
    this.save();
    return true;
  }
}

export type ClimbAttemptRecordInput = HillClimbAttemptInput;
