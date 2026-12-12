# 0406. Worker batches are call-local

Status: accepted

## Context

A child runs in its own workspace, while the root RLM binding store and streamed
read cache belong to the session. Locking those stores would prevent races but
would still let a sibling consume another worker's reads or overwrite its values.

## Decision

Choose one `GRAFF_WORKER_POLICY` at process startup, shared by terminal and ACP.
`native-v1` uses existing native calls. `batch-v1` additionally advertises an
ordered RLM batch to eligible writable children when local tools and RLM are on.
`context-v1` adds up to two first-read path hints derived only from the assigned
repair brief. Hints do not attach files or count as reads. Unknown names fail
startup rather than silently contaminating a comparison.

Worker scripts have at most 12 statements and use call-local bindings. They do
not speculate, import or publish session bindings, or access the root live cache.
Only native file operations and shell commands run inside the script, through
the owning worker's approval and execution gates. Nested delegation, model calls
and MCP fan-out are not batch operations. Direct catalog calls remain available
under their own policies. Read-only workers, synthesis and judges do not gain a
batch tool. Resume starts a new batch, not a persistent interpreter.

## Consequences

Keep policy names stable; introduce a new arm for a different behavior. Compare
one change at a time using the frozen split in `graff-evals/WORKER-MATRIX.md`.
Require worker reports, unchanged pass rates or better, a gain beyond measured
noise on training tasks and a gain on held-out tasks. Results are advisory;
evaluation cannot change a running agent or promote a policy automatically.
