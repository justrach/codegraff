# Live format comparison: results

The run behind these numbers (2026-12-02), from [LIVE.md](../LIVE.md): one
model, five runs per task and policy, interleaved in pairs, on a Mac that was in
use at the time. Aggregate numbers only.

**Tasks run:** `file_info`, `validation`, `child_label`, `toggle` (the existing
synthetic tasks, live) and `checklist` (multi-step). **Cut for the token
budget:** `keypad` (multi-step; about 250k input tokens a run projected) and the
fixture `calculator` task, whose steps (type, submit, read a changed value)
`validation` and `toggle` already cover. Both remain defined and runnable.

**Harness errors:** 20 of 50 runs read the fixture's window as off the user's
current Space, because the person using the Mac was on another Space. Both
arms of 9 pairs were hit, and one arm of 2 more. nanocua replies
that the window is out of reach, and the agent stops after one read, as it is
told to. This run's harness predates the explicit check (`off_space` in
`live_server.py`) and labeled them `gave_up`. They were relabeled
`window_off_space` by that reply's exact size (266 bytes in lines, 223 bytes in
compact, one read, one call), which no task-bearing read matches. Of 25 pairs,
14 are complete.

**Token counts** are the provider's, for graff's whole agent: about 9-10k input
tokens of fixed prompt and tool catalog per model call. Observations are about
1-2% of input tokens here, because these windows are small.

50 runs, 20 harness errors (excluded from pass rates).
Total input tokens 2,489,310, output tokens 8,291 (as reported by the provider).

## Pass rate and cost per run

Pass rate with Wilson 95% interval. Other columns: median (min–max) per run.

| Task | Arm | Pass | Rate [95% CI] | Tool calls | Tree reads | Diff reads | Observation bytes | Input tokens | Output tokens | Wall s | Capture ms/read |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| checklist | lines (default) | 3/4 | 75% [30%–95%] | 12 (10–12) | 5 (4–5) | 0 (0–0) | 1,812 (1,296–1,880) | 140,692 (124,899–147,411) | 376 (346–447) | 39.1 (32.8–41.3) | 33 (13–931) |
| checklist | compact | 3/3 | 100% [44%–100%] | 12 (11–12) | 5 (4–5) | 2 (2–2) | 1,830 (1,522–1,830) | 144,284 (135,382–146,754) | 370 (350–380) | 38.5 (35.8–41.2) | 34 (21–114) |
| child_label | lines (default) | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 0 (0–0) | 784 (784–784) | 38,300 (38,300–38,300) | 139 (137–139) | 14.6 (12.4–32.4) | 64 (17–101) |
| child_label | compact | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 1 (1–1) | 739 (581–739) | 38,219 (38,219–47,936) | 139 (119–139) | 12.7 (12.6–17.5) | 82 (43–180) |
| file_info | lines (default) | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 0 (0–0) | 657 (657–657) | 38,838 (38,274–48,279) | 175 (173–186) | 16.0 (13.5–16.8) | 70 (33–110) |
| file_info | compact | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 1 (1–1) | 724 (724–724) | 48,259 (38,804–48,793) | 173 (166–179) | 15.4 (14.7–15.6) | 72 (37–138) |
| toggle | lines (default) | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 0 (0–0) | 626 (626–626) | 48,716 (48,170–48,716) | 135 (131–156) | 14.1 (12.9–20.7) | 73 (34–120) |
| toggle | compact | 2/2 | 100% [34%–100%] | 3 (3–3) | 2 (2–2) | 1 (1–1) | 701 (701–701) | 43,428 (38,160–48,696) | 141 (136–146) | 13.3 (12.6–14.0) | 84 (46–148) |
| validation | lines (default) | 3/3 | 100% [44%–100%] | 4 (4–5) | 2 (2–3) | 0 (0–0) | 687 (687–990) | 48,740 (48,740–69,911) | 187 (187–223) | 17.6 (15.3–22.0) | 42 (15–149) |
| validation | compact | 3/3 | 100% [44%–100%] | 4 (4–4) | 2 (2–2) | 1 (1–1) | 784 (784–784) | 48,741 (48,731–59,164) | 187 (170–198) | 15.9 (15.7–18.8) | 77 (40–114) |
| **all** | lines (default) | 15/16 | 94% [72%–99%] | 3 (3–12) | 2 (2–5) | 0 (0–0) | 736 (626–1,880) | 48,716 (38,274–147,411) | 180 (131–447) | 17.2 (12.4–41.3) | 42 (13–931) |
| **all** | compact | 14/14 | 100% [78%–100%] | 3 (3–12) | 2 (2–5) | 1 (1–2) | 739 (581–1,830) | 48,714 (38,160–146,754) | 172 (119–380) | 15.7 (12.6–41.2) | 51 (21–180) |

## Paired comparison (compact vs lines, same task and repetition)

14 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 1, exact McNemar p = 1.000; pass-rate difference (compact − lines) +7 points, paired bootstrap 95% CI [+0, +21].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 2 | 1 | 11 | 1.000 | 1.00 |
| Tree reads | 2 | 1 | 11 | 1.000 | 1.00 |
| Observation bytes | 6 | 8 | 0 | 0.791 | 1.10 |
| Input tokens | 8 | 6 | 0 | 0.791 | 1.00 |
| Output tokens | 7 | 6 | 1 | 1.000 | 0.99 |
| Wall time | 10 | 4 | 0 | 0.180 | 0.97 |
| Capture time (all reads) | 2 | 12 | 0 | 0.013 | 1.14 |

## Task failures by reason

| Reason | lines (default) | compact |
| --- | --- | --- |
| gave_up | 1 | 0 |

## Harness errors by reason (excluded)

| Reason | lines (default) | compact |
| --- | --- | --- |
| window_off_space | 9 | 11 |

## Verdict

Not distinguishable from noise at this sample size: 1 of 14 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.
