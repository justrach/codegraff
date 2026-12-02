# Live format comparison: results

Two runs of [LIVE.md](../LIVE.md) on 2026-12-02, with one model, interleaved
pairs, and a Mac that was in use at the time. Aggregate numbers only. Token
counts are the provider's, for graff's whole agent: about 9-10k input tokens of
fixed prompt and tool catalog per model call.

## Summary

| Question | Answer | Distinguishable from noise? |
| --- | --- | --- |
| Pass rate | Run 2: 17/17 vs 17/17. Merged: lines 32/33 (97%, 85–99%), compact 31/31 (100%, 89–100%); 1 of 31 pairs disagrees | No (exact McNemar p = 1.00) |
| Failure reasons | No stale-id or wrong-element failures in either format; one `gave_up` (lines, run 1) | No |
| Observation bytes | Large window: compact 0.55× lines per run (first read 6.1 vs 10.3 KB; later reads 0.4–0.7 KB diffs vs 1.5–3.5 KB). Small single-step windows: 1.10×, since compact's full tree prints more per element | Large window: yes (11 of 11 pairs, p = 0.001). Small: no (p = 0.55) |
| Input tokens, large window | `tracker_done` 0.84× (5 of 6 pairs lower); `tracker_edit` 0.98× (compact made one more call in 3 of 5 pairs); pooled 0.92× | No (p = 0.22, 1.00, 0.23) |
| Input tokens, multi-step | `keypad` 1.10× (small window); all multi-step 1.00× | No |
| Capture time | Compact slower: 1.59× per run in run 2 (1.75× on the large window), 16 of 17 pairs; merged 28 of 31 | Yes (p < 0.001) |
| Tool calls, tree reads, wall time | Equal (medians 1.00×) | No |

## Run 2

**Tasks:** `keypad` (multi-step, small window), and `tracker_done` and
`tracker_edit` on the tracker window: 8 groups of 7 task rows, a status line
and a Details form, about 300 elements (10.3 KB as lines, 6.1 KB as a full
compact tree). The earlier tasks stay in the eval but weren't rerun, to stay
within the token budget; their valid pairs from run 1 are in the merged tables.

**Runs:** 6 per task and format, trimmed from 8 to fit the budget, with the
first pair of each task serving as its pilot. The budget stop came before
`tracker_edit`'s sixth pair, so it has 5 pairs.

**Space handling:** before each run, the runner checked (from the window list
only, spending no tokens) that the fixture window was on the user's current
Space. No run had to wait or be deferred, and none hit a harness error.


34 runs, 0 harness errors (excluded from pass rates).
Input tokens in these runs 3,305,854, output tokens 9,330 (as reported by the provider; attempts replaced by a retry are not counted here).

### Pass rate and cost per run

Pass rate with Wilson 95% interval. Other columns: median (min–max) per run.

| Task | Arm | Pass | Rate [95% CI] | Tool calls | Tree reads | Diff reads | Observation bytes | Input tokens | Output tokens | Wall s | Capture ms/read |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| keypad | lines (default) | 6/6 | 100% [61%–100%] | 11 (11–12) | 2 (2–3) | 0 (0–0) | 1,052 (1,050–1,578) | 124,494 (118,848–130,579) | 378 (310–408) | 35.4 (31.8–38.7) | 44 (29–123) |
| keypad | compact | 6/6 | 100% [61%–100%] | 11 (11–13) | 2 (2–4) | 1 (1–2) | 843 (843–1,686) | 130,158 (130,158–152,409) | 310 (310–372) | 35.4 (31.4–38.6) | 51 (31–130) |
| tracker_done | lines (default) | 6/6 | 100% [61%–100%] | 4 (4–4) | 2 (2–2) | 0 (0–0) | 11,832 (11,803–11,861) | 72,314 (62,229–72,347) | 151 (146–172) | 16.5 (15.8–23.1) | 72 (24–134) |
| tracker_done | compact | 6/6 | 100% [61%–100%] | 4 (4–4) | 2 (2–2) | 1 (1–1) | 6,571 (6,571–6,571) | 56,083 (56,078–66,173) | 181 (165–191) | 16.3 (15.8–17.7) | 120 (84–162) |
| tracker_edit | lines (default) | 5/5 | 100% [57%–100%] | 6 (6–7) | 2 (2–3) | 0 (0–0) | 13,134 (13,087–16,672) | 91,259 (90,169–112,626) | 299 (289–354) | 23.4 (22.7–27.1) | 69 (32–129) |
| tracker_edit | compact | 5/5 | 100% [57%–100%] | 7 (6–8) | 3 (2–3) | 2 (1–2) | 7,230 (6,521–7,230) | 95,856 (82,732–108,468) | 338 (266–391) | 27.1 (22.3–30.5) | 132 (83–455) |
| **all** | lines (default) | 17/17 | 100% [82%–100%] | 6 (4–12) | 2 (2–3) | 0 (0–0) | 11,803 (1,050–16,672) | 91,259 (62,229–130,579) | 299 (146–408) | 23.4 (15.8–38.7) | 68 (24–134) |
| **all** | compact | 17/17 | 100% [82%–100%] | 7 (4–13) | 2 (2–4) | 1 (1–2) | 6,571 (843–7,230) | 95,856 (56,078–152,409) | 310 (165–391) | 27.1 (15.8–38.6) | 103 (31–455) |

### Paired comparison (compact vs lines, same task and repetition)

17 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 0, exact McNemar p = 1.000; pass-rate difference (compact − lines) +0 points, paired bootstrap 95% CI [+0, +0].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 1 | 4 | 12 | 0.375 | 1.00 |
| Tree reads | 1 | 2 | 14 | 1.000 | 1.00 |
| Observation bytes | 16 | 1 | 0 | 0.000 | 0.55 |
| Input tokens | 9 | 8 | 0 | 1.000 | 1.00 |
| Output tokens | 6 | 10 | 1 | 0.454 | 1.05 |
| Wall time | 8 | 9 | 0 | 1.000 | 1.00 |
| Capture time (all reads) | 1 | 16 | 0 | 0.000 | 1.59 |

Not distinguishable from noise at this sample size: 0 of 17 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

#### Paired: large window (tracker_done, tracker_edit)

11 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 0, exact McNemar p = 1.000; pass-rate difference (compact − lines) +0 points, paired bootstrap 95% CI [+0, +0].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 0 | 3 | 8 | 0.250 | 1.00 |
| Tree reads | 0 | 1 | 10 | 1.000 | 1.00 |
| Observation bytes | 11 | 0 | 0 | 0.001 | 0.55 |
| Input tokens | 8 | 3 | 0 | 0.227 | 0.92 |
| Output tokens | 2 | 9 | 0 | 0.065 | 1.13 |
| Wall time | 5 | 6 | 0 | 1.000 | 1.00 |
| Capture time (all reads) | 0 | 11 | 0 | 0.001 | 1.75 |

Not distinguishable from noise at this sample size: 0 of 11 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

#### Paired: multi-step (keypad, tracker_done, tracker_edit)

17 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 0, exact McNemar p = 1.000; pass-rate difference (compact − lines) +0 points, paired bootstrap 95% CI [+0, +0].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 1 | 4 | 12 | 0.375 | 1.00 |
| Tree reads | 1 | 2 | 14 | 1.000 | 1.00 |
| Observation bytes | 16 | 1 | 0 | 0.000 | 0.55 |
| Input tokens | 9 | 8 | 0 | 1.000 | 1.00 |
| Output tokens | 6 | 10 | 1 | 0.454 | 1.05 |
| Wall time | 8 | 9 | 0 | 1.000 | 1.00 |
| Capture time (all reads) | 1 | 16 | 0 | 0.000 | 1.59 |

Not distinguishable from noise at this sample size: 0 of 17 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

#### Paired: tracker_done (tracker_done)

6 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 0, exact McNemar p = 1.000; pass-rate difference (compact − lines) +0 points, paired bootstrap 95% CI [+0, +0].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 0 | 0 | 6 | 1.000 | 1.00 |
| Tree reads | 0 | 0 | 6 | 1.000 | 1.00 |
| Observation bytes | 6 | 0 | 0 | 0.031 | 0.56 |
| Input tokens | 5 | 1 | 0 | 0.219 | 0.84 |
| Output tokens | 1 | 5 | 0 | 0.219 | 1.18 |
| Wall time | 4 | 2 | 0 | 0.688 | 0.99 |
| Capture time (all reads) | 0 | 6 | 0 | 0.031 | 1.71 |

Not distinguishable from noise at this sample size: 0 of 6 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

#### Paired: tracker_edit (tracker_edit)

5 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 0, exact McNemar p = 1.000; pass-rate difference (compact − lines) +0 points, paired bootstrap 95% CI [+0, +0].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 0 | 3 | 2 | 0.250 | 1.14 |
| Tree reads | 0 | 1 | 4 | 1.000 | 1.00 |
| Observation bytes | 5 | 0 | 0 | 0.062 | 0.50 |
| Input tokens | 3 | 2 | 0 | 1.000 | 0.98 |
| Output tokens | 1 | 4 | 0 | 0.375 | 1.07 |
| Wall time | 1 | 4 | 0 | 0.375 | 1.08 |
| Capture time (all reads) | 0 | 5 | 0 | 0.062 | 1.99 |

Not distinguishable from noise at this sample size: 0 of 5 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

#### Paired: keypad (keypad)

6 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 0, exact McNemar p = 1.000; pass-rate difference (compact − lines) +0 points, paired bootstrap 95% CI [+0, +0].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 1 | 1 | 4 | 1.000 | 1.00 |
| Tree reads | 1 | 1 | 4 | 1.000 | 1.00 |
| Observation bytes | 5 | 1 | 0 | 0.219 | 0.80 |
| Input tokens | 1 | 5 | 0 | 0.219 | 1.10 |
| Output tokens | 4 | 1 | 1 | 0.375 | 0.82 |
| Wall time | 3 | 3 | 0 | 1.000 | 0.98 |
| Capture time (all reads) | 1 | 5 | 0 | 0.219 | 1.14 |

Not distinguishable from noise at this sample size: 0 of 6 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

### Observation size per read

Median bytes of the first read and of later reads, per run.

| Task | Arm | First read | Later reads | Later reads that were diffs |
| --- | --- | --- | --- | --- |
| keypad | lines (default) | 525 (524–525) | 527 (526–527) | 0/7 |
| keypad | compact | 529 (529–529) | 314 (313–530) | 7/8 |
| tracker_done | lines (default) | 10,263 (10,263–10,263) | 1,569 (1,540–1,598) | 0/6 |
| tracker_done | compact | 6,098 (6,098–6,098) | 473 (473–473) | 6/6 |
| tracker_edit | lines (default) | 10,263 (10,263–10,263) | 2,871 (2,824–3,471) | 0/7 |
| tracker_edit | compact | 6,098 (6,098–6,098) | 462 (423–670) | 8/8 |

### Task failures by reason

| Reason | lines (default) | compact |
| --- | --- | --- |
| (none) | 0 | 0 |

### Harness errors by reason (excluded)

| Reason | lines (default) | compact |
| --- | --- | --- |
| (none) | 0 | 0 |

## Run 1

**Tasks:** `file_info`, `validation`, `child_label`, `toggle` and `checklist`,
5 runs per task and format.

**Harness errors:** 20 of 50 runs lost the window to another Space (both arms of
9 pairs, one arm of 2 more). That run predated the Space check and the explicit
`off_space` flag, so these runs were relabeled by the exact size of nanocua's
off-Space reply (266 bytes in lines, 223 in compact, after one read and one
call). 14 of 25 pairs are complete.


50 runs, 20 harness errors (excluded from pass rates).
Input tokens in these runs 2,489,310, output tokens 8,291 (as reported by the provider; attempts replaced by a retry are not counted here).

### Pass rate and cost per run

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

### Paired comparison (compact vs lines, same task and repetition)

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

Not distinguishable from noise at this sample size: 1 of 14 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

### Observation size per read

Median bytes of the first read and of later reads, per run.

| Task | Arm | First read | Later reads | Later reads that were diffs |
| --- | --- | --- | --- | --- |

### Task failures by reason

| Reason | lines (default) | compact |
| --- | --- | --- |
| gave_up | 1 | 0 |

### Harness errors by reason (excluded)

| Reason | lines (default) | compact |
| --- | --- | --- |
| window_off_space | 9 | 11 |

## Runs 1 and 2 merged

84 runs, 20 harness errors (excluded from pass rates).
Input tokens in these runs 5,795,164, output tokens 17,621 (as reported by the provider; attempts replaced by a retry are not counted here).

### Pass rate and cost per run

Pass rate with Wilson 95% interval. Other columns: median (min–max) per run.

| Task | Arm | Pass | Rate [95% CI] | Tool calls | Tree reads | Diff reads | Observation bytes | Input tokens | Output tokens | Wall s | Capture ms/read |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| checklist | lines (default) | 3/4 | 75% [30%–95%] | 12 (10–12) | 5 (4–5) | 0 (0–0) | 1,812 (1,296–1,880) | 140,692 (124,899–147,411) | 376 (346–447) | 39.1 (32.8–41.3) | 33 (13–931) |
| checklist | compact | 3/3 | 100% [44%–100%] | 12 (11–12) | 5 (4–5) | 2 (2–2) | 1,830 (1,522–1,830) | 144,284 (135,382–146,754) | 370 (350–380) | 38.5 (35.8–41.2) | 34 (21–114) |
| child_label | lines (default) | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 0 (0–0) | 784 (784–784) | 38,300 (38,300–38,300) | 139 (137–139) | 14.6 (12.4–32.4) | 64 (17–101) |
| child_label | compact | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 1 (1–1) | 739 (581–739) | 38,219 (38,219–47,936) | 139 (119–139) | 12.7 (12.6–17.5) | 82 (43–180) |
| file_info | lines (default) | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 0 (0–0) | 657 (657–657) | 38,838 (38,274–48,279) | 175 (173–186) | 16.0 (13.5–16.8) | 70 (33–110) |
| file_info | compact | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 1 (1–1) | 724 (724–724) | 48,259 (38,804–48,793) | 173 (166–179) | 15.4 (14.7–15.6) | 72 (37–138) |
| keypad | lines (default) | 6/6 | 100% [61%–100%] | 11 (11–12) | 2 (2–3) | 0 (0–0) | 1,052 (1,050–1,578) | 124,494 (118,848–130,579) | 378 (310–408) | 35.4 (31.8–38.7) | 44 (29–123) |
| keypad | compact | 6/6 | 100% [61%–100%] | 11 (11–13) | 2 (2–4) | 1 (1–2) | 843 (843–1,686) | 130,158 (130,158–152,409) | 310 (310–372) | 35.4 (31.4–38.6) | 51 (31–130) |
| toggle | lines (default) | 3/3 | 100% [44%–100%] | 3 (3–3) | 2 (2–2) | 0 (0–0) | 626 (626–626) | 48,716 (48,170–48,716) | 135 (131–156) | 14.1 (12.9–20.7) | 73 (34–120) |
| toggle | compact | 2/2 | 100% [34%–100%] | 3 (3–3) | 2 (2–2) | 1 (1–1) | 701 (701–701) | 43,428 (38,160–48,696) | 141 (136–146) | 13.3 (12.6–14.0) | 84 (46–148) |
| tracker_done | lines (default) | 6/6 | 100% [61%–100%] | 4 (4–4) | 2 (2–2) | 0 (0–0) | 11,832 (11,803–11,861) | 72,314 (62,229–72,347) | 151 (146–172) | 16.5 (15.8–23.1) | 72 (24–134) |
| tracker_done | compact | 6/6 | 100% [61%–100%] | 4 (4–4) | 2 (2–2) | 1 (1–1) | 6,571 (6,571–6,571) | 56,083 (56,078–66,173) | 181 (165–191) | 16.3 (15.8–17.7) | 120 (84–162) |
| tracker_edit | lines (default) | 5/5 | 100% [57%–100%] | 6 (6–7) | 2 (2–3) | 0 (0–0) | 13,134 (13,087–16,672) | 91,259 (90,169–112,626) | 299 (289–354) | 23.4 (22.7–27.1) | 69 (32–129) |
| tracker_edit | compact | 5/5 | 100% [57%–100%] | 7 (6–8) | 3 (2–3) | 2 (1–2) | 7,230 (6,521–7,230) | 95,856 (82,732–108,468) | 338 (266–391) | 27.1 (22.3–30.5) | 132 (83–455) |
| validation | lines (default) | 3/3 | 100% [44%–100%] | 4 (4–5) | 2 (2–3) | 0 (0–0) | 687 (687–990) | 48,740 (48,740–69,911) | 187 (187–223) | 17.6 (15.3–22.0) | 42 (15–149) |
| validation | compact | 3/3 | 100% [44%–100%] | 4 (4–4) | 2 (2–2) | 1 (1–1) | 784 (784–784) | 48,741 (48,731–59,164) | 187 (170–198) | 15.9 (15.7–18.8) | 77 (40–114) |
| **all** | lines (default) | 32/33 | 97% [85%–99%] | 4 (3–12) | 2 (2–5) | 0 (0–0) | 1,052 (626–16,672) | 72,337 (38,274–147,411) | 187 (131–447) | 22.7 (12.4–41.3) | 42 (13–931) |
| **all** | compact | 31/31 | 100% [89%–100%] | 4 (3–13) | 2 (2–5) | 1 (1–2) | 843 (581–7,230) | 66,173 (38,160–152,409) | 191 (119–391) | 17.7 (12.6–41.2) | 92 (21–455) |

### Paired comparison (compact vs lines, same task and repetition)

31 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 1, exact McNemar p = 1.000; pass-rate difference (compact − lines) +3 points, paired bootstrap 95% CI [+0, +10].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 3 | 5 | 23 | 0.727 | 1.00 |
| Tree reads | 3 | 3 | 25 | 1.000 | 1.00 |
| Observation bytes | 22 | 9 | 0 | 0.029 | 0.80 |
| Input tokens | 17 | 14 | 0 | 0.720 | 1.00 |
| Output tokens | 13 | 16 | 2 | 0.711 | 1.01 |
| Wall time | 18 | 13 | 0 | 0.473 | 0.99 |
| Capture time (all reads) | 3 | 28 | 0 | 0.000 | 1.28 |

Not distinguishable from noise at this sample size: 1 of 31 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

#### Paired: large window (tracker_done, tracker_edit)

11 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 0, exact McNemar p = 1.000; pass-rate difference (compact − lines) +0 points, paired bootstrap 95% CI [+0, +0].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 0 | 3 | 8 | 0.250 | 1.00 |
| Tree reads | 0 | 1 | 10 | 1.000 | 1.00 |
| Observation bytes | 11 | 0 | 0 | 0.001 | 0.55 |
| Input tokens | 8 | 3 | 0 | 0.227 | 0.92 |
| Output tokens | 2 | 9 | 0 | 0.065 | 1.13 |
| Wall time | 5 | 6 | 0 | 1.000 | 1.00 |
| Capture time (all reads) | 0 | 11 | 0 | 0.001 | 1.75 |

Not distinguishable from noise at this sample size: 0 of 11 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

#### Paired: multi-step (checklist, keypad, tracker_done, tracker_edit)

20 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 1, exact McNemar p = 1.000; pass-rate difference (compact − lines) +5 points, paired bootstrap 95% CI [+0, +15].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 2 | 5 | 13 | 0.453 | 1.00 |
| Tree reads | 2 | 3 | 15 | 1.000 | 1.00 |
| Observation bytes | 18 | 2 | 0 | 0.000 | 0.56 |
| Input tokens | 10 | 10 | 0 | 1.000 | 1.00 |
| Output tokens | 7 | 12 | 1 | 0.359 | 1.05 |
| Wall time | 10 | 10 | 0 | 1.000 | 1.00 |
| Capture time (all reads) | 2 | 18 | 0 | 0.000 | 1.40 |

Not distinguishable from noise at this sample size: 1 of 20 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

#### Paired: small single-step (child_label, file_info, toggle, validation)

11 complete pairs. Pass/fail: lines-only passes 0, compact-only passes 0, exact McNemar p = 1.000; pass-rate difference (compact − lines) +0 points, paired bootstrap 95% CI [+0, +0].

| Metric | Compact lower | Compact higher | Ties | Sign test p | Median compact/lines ratio |
| --- | --- | --- | --- | --- | --- |
| Tool calls | 1 | 0 | 10 | 1.000 | 1.00 |
| Tree reads | 1 | 0 | 10 | 1.000 | 1.00 |
| Observation bytes | 4 | 7 | 0 | 0.549 | 1.10 |
| Input tokens | 7 | 4 | 0 | 0.549 | 1.00 |
| Output tokens | 6 | 4 | 1 | 0.754 | 0.99 |
| Wall time | 8 | 3 | 0 | 0.227 | 0.96 |
| Capture time (all reads) | 1 | 10 | 0 | 0.012 | 1.14 |

Not distinguishable from noise at this sample size: 0 of 11 pairs disagree (exact McNemar p = 1.00). A difference would need at least 6 discordant pairs, all favoring one arm, to reach p < 0.05.

### Observation size per read

Median bytes of the first read and of later reads, per run.

| Task | Arm | First read | Later reads | Later reads that were diffs |
| --- | --- | --- | --- | --- |
| keypad | lines (default) | 525 (524–525) | 527 (526–527) | 0/7 |
| keypad | compact | 529 (529–529) | 314 (313–530) | 7/8 |
| tracker_done | lines (default) | 10,263 (10,263–10,263) | 1,569 (1,540–1,598) | 0/6 |
| tracker_done | compact | 6,098 (6,098–6,098) | 473 (473–473) | 6/6 |
| tracker_edit | lines (default) | 10,263 (10,263–10,263) | 2,871 (2,824–3,471) | 0/7 |
| tracker_edit | compact | 6,098 (6,098–6,098) | 462 (423–670) | 8/8 |

### Task failures by reason

| Reason | lines (default) | compact |
| --- | --- | --- |
| gave_up | 1 | 0 |

### Harness errors by reason (excluded)

| Reason | lines (default) | compact |
| --- | --- | --- |
| window_off_space | 9 | 11 |
