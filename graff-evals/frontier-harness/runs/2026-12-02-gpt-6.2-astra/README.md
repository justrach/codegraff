# DeepSWE 9, three arms, 2026-12-02

Nine DeepSWE tasks, one attempt each, three arms that differ in one thing at a time:

| arm | binary | request |
|---|---|---|
| `baseline` | release 0.302.74.88 | one `user` turn |
| `branch-solo` | swarm follow-up branch | one `user` turn |
| `branch-swarm` | swarm follow-up branch | one `swarm` turn, up to 6 workers |

Root model `gpt-6.2-astra`, worker model `gpt-6.2-sol`, medium effort, `graff --json --yolo`,
no benchmark prompt append, 2 CPUs and 8 GB per task container, 5400 s cap. The runner is
the `--json` client: any `ask_user` gets one fixed reply (see `../../PROTOCOL.md`); each
`meta.json` lists the questions asked.

## Result

| arm | solved | wall, 9 tasks | model calls | tool calls | input tokens | output tokens |
|---|---|---|---|---|---|---|
| baseline | 5/9 | 2971 s | 269 | 347 | 8.56 M | 77 k |
| branch-solo | 5/9 | 3025 s | 293 | 370 | 9.54 M | 81 k |
| branch-swarm | 5/9 | 2626 s | 639 | 865 | 12.64 M | 146 k |

| task | baseline | branch-solo | branch-swarm |
|---|---|---|---|
| httpx-multipart-response-parsing | pass | pass | pass |
| katex-multicolumn-array-spans | pass | pass | pass |
| scc-bounded-memory-spilling | pass | pass | pass |
| fastapi-deprecation-response-headers | pass | pass | fail (p2p 0.9997) |
| python-statemachine-state-data-scoping | pass | fail (f2p 0.958) | pass |
| expr-try-catch-errors | fail (f2p 0.975) | pass | fail (f2p 0.987) |
| arktype-json-schema-refs-dependencies | fail (f2p 0.92) | fail (f2p 0.92) | pass |
| meriyah-explicit-resource-declarations | fail (f2p 0.959) | fail (f2p 0.959) | fail (f2p 0.939) |
| anko-typed-variable-bindings | fail (f2p 0.556) | fail (f2p 0.556) | fail (f2p 0.111) |

The swarm did not change the solve rate on these tasks. It finished about 12% sooner in
wall time and used about 2.3 times the model calls. Every swarm task started 3 to 6
workers and every worker reported.

## Grading

Each patch was graded twice with the task's own verifier (`grades-pass1.jsonl` at two
tasks at a time, `grades-pass2.jsonl` one at a time). 26 of 27 grades agree. The one that
differs is `branch-swarm` katex: pass 1 reported `apply_failed`, pass 2 and a separate
single-task grade both pass, and the patch applies cleanly in a fresh task container.
The tables use pass 2; `compare.txt` is generated from it.

## Limits

- One attempt per task: a one-task difference between arms is within run-to-run noise.
- Not comparable to the published board: another model, Docker with x86 emulation rather
  than the board's restored VMs, open network, uncommitted work counted, our own grading.
- The solo arms could also start workers (`workers` column in `compare.txt`); none did.

## Earlier patches, re-graded

`regrade-earlier/` re-grades the patches under `../../patches/` with the corrected grader
(the earlier grader applied each patch twice, which scored any patch that adds a file as
`apply_failed`): `kimi-k3` 5/9, `grok-4.6` 4/9, one grading pass each. Those runs used the
earlier protocol (see `../../PROTOCOL.md`), not the arm protocol above.

## Layout

`<arm>/<task>/`: `events.jsonl.gz` (the full `--json` stream, with the client's answers
inline), `patch.diff`, `grade.json`, `meta.json`, `stderr.txt.gz`, and `state/` (session,
traces and worker reports from the container). Everything went through
`../../scrub_traces.py`; `patch.diff` is scrubbed text, so re-grade from an original run,
not from this copy.
