# 0394. A lean scored run carries eval

Status: accepted 2026-12-06

## Context

A one-shot run (`-p`) implies `--lean`, which cuts the root catalog to a short
keep-list (`no_local_tools.lean_tools`). `eval` is not on that list, and under
lean the folded-tool listing on `load_tool_schemas` is empty too, so a lean
request names no way to reach `eval` at all.

With `--eval <cmd>` set, the eval steering tells the model to call `eval`, and
the completion gate refuses `attempt_completion` until an eval after the last
change meets the target. A lean scored run therefore could not finish: the
model fixed the code, reported that no `eval` tool was available, and the run
spent its model-call budget and ended `failed` with reason `unfinished_work`
(exit 2). The same run with `--no-lean` completed normally.

## Decision

- **`--eval` keeps `eval` on the lean catalog.** `args.zig` sets
  `no_local_tools.eval_configured` beside `lean` before the first catalog
  render, and `leanKeeps("eval")` holds while it is set.
- **It is listed, not folded.** While lean and an eval command are both set,
  `native_fold.isFolded("eval")` is false, so the tool ships with its real
  schema on the first request under both catalog layouts and needs no
  `load_tool_schemas` call.
- **Nothing else moves.** Without `--eval` the lean catalog is byte-identical
  to before. Outside lean, `eval` stays in `native_fold.folded` and loads on
  first use as before. The tool-catalog conformance cube (`spec/kernels/tool_catalog`)
  holds `eval_configured` off: like `rlm`, it is a session overlay outside
  the cube.

## Consequences

A lean scored request carries one more tool schema (about 0.5 KB). That cost
falls only on runs that cannot complete without the tool. Tier 2 case
`lean-oneshot-eval-reaches-met-score` runs a lean one-shot with an eval command
to a met score and fails if the first request does not carry `eval`.
Revisit if lean gains another verifier the completion gate accepts, or if the
gate stops requiring an `eval` score.
