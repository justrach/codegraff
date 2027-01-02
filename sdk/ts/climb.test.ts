import { describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  CLIMB_SCHEMA,
  HillClimbCoordinator,
  climbFailureFingerprint,
  listClimbRuns,
  previewClimbGitHubExport,
  readClimbHistory,
  redactClimbText,
} from "./climb.ts";

describe("climb SDK schema and redacted export (#2075)", () => {
  test("persists shared budget across resume and emits redacted zero-remote-write previews", () => {
    const root = mkdtempSync(join(tmpdir(), "graff-climb-"));
    try {
      const task = {
        id: "t-sdk",
        title: "reload keeps form value",
        base_sha: "deadbeef0000",
        checks: ["bun test form.test.ts"],
        held_out_checks: ["bun test holdout.test.ts"],
      };
      const first = new HillClimbCoordinator(root, "run-1", task, { max_attempts: 2, max_calls: 2 });
      expect(
        first.recordAttempt({
          agentId: "watcher",
          hypothesis: "skip reload",
          branch: "graff/climb/run-1/watcher",
          worktreePath: join(root, ".graff/worktrees/climb-run-1-watcher"),
          isolationMode: "worktree_only",
          outcome: "rejected_held_out",
          passingChecks: 1,
          failingChecks: 1,
          skippedChecks: 1,
          heldOutPassed: false,
          durationMs: 42,
          stopReason: "held_out_failed",
        }),
      ).toBe(true);

      // Re-instantiate coordinator (resume) — must retain spent_attempts=1 out of 2.
      const resumed = new HillClimbCoordinator(root, "run-1", task, { max_attempts: 2, max_calls: 2 });
      expect(
        resumed.recordAttempt({
          agentId: "runtime",
          hypothesis: "keep state",
          branch: "graff/climb/run-1/runtime",
          worktreePath: join(root, ".graff/worktrees/climb-run-1-runtime"),
          isolationMode: "worktree_only",
          outcome: "failed_checks",
          passingChecks: 0,
          failingChecks: 1,
          skippedChecks: 0,
          heldOutPassed: false,
          durationMs: 18,
          stopReason: "exhausted_attempts",
        }),
      ).toBe(true);
      expect(
        resumed.recordAttempt({
          agentId: "runtime",
          hypothesis: "over budget",
          branch: "graff/climb/run-1/runtime",
          worktreePath: join(root, ".graff/worktrees/climb-run-1-runtime"),
          isolationMode: "worktree_only",
          outcome: "accepted",
          passingChecks: 2,
          failingChecks: 0,
          skippedChecks: 0,
          heldOutPassed: true,
          durationMs: 10,
        }),
      ).toBe(false);

      expect(listClimbRuns(root)).toEqual(["run-1"]);
      const view = readClimbHistory(root, "run-1");
      expect(view.manifest.schema).toBe(CLIMB_SCHEMA);
      expect(view.manifest.budget.spent_attempts).toBe(2);
      expect(view.history.length).toBe(2);
      expect(view.history[0]?.outcome).toBe("rejected_held_out");
      expect(view.history[0]?.skipped_checks).toBe(1);

      const mPath = join(root, ".graff/climb/run-1/manifest.json");
      view.manifest.baseline.observed_failure = "GH_TOKEN=ghp_abc123 sk-xyz999 /Users/alice/repo/a.ts boom";
      writeFileSync(mPath, JSON.stringify(view.manifest, null, 2));

      const preview = previewClimbGitHubExport(root, "run-1");
      expect(preview.mode).toBe("issue");
      expect(preview.remote_written).toBe(false);
      expect(preview.body_markdown).not.toContain("ghp_abc123");
      expect(preview.body_markdown).not.toContain("sk-xyz999");
      expect(preview.body_markdown).not.toContain("/Users/alice");
      expect(preview.body_markdown).toContain("[REDACTED]");
      expect(preview.body_markdown).toContain("<home>/");
      expect(preview.fingerprint).toBe(climbFailureFingerprint(task.checks[0], view.manifest.baseline.observed_failure));
      expect(redactClimbText("cg_sk_12345 /home/bob/p")).toBe("[REDACTED] <home>/p");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});
