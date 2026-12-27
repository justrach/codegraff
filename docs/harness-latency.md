# Local harness latency measurements

Run this opt-in probe against a built graff binary:

```sh
python3 scripts/bench-harness-latency.py --out /tmp/graff-latency.json
python3 scripts/bench-harness-latency.py --tool-steps 1 --out /tmp/graff-tool-latency.json
```

It starts an immediate streaming model on loopback port 1234, uses a temporary
home and workspace, and runs three independent 100-turn sessions by default.
The port must be free; an existing server is never reused or terminated. There
are no paid inference calls. Provider credentials and custom configuration are
not inherited. Every request has a synthetic user payload (4096 bytes by
default), a tiny fixed response, and optionally one to three real local
`read_file` steps. Temporary sessions are removed on exit.

Use `--graff` for a particular binary, `--repeats 10` for more samples,
`--turns 200` for longer history, and `--payload-bytes 16384` for larger requests.
Use `--payload-kind code` to exercise quoted strings, backslashes, and newlines
instead of plain ASCII. Compare the same payload kind between binaries.
The local context limit is raised and usage is fixed to keep this a growing
history experiment; this does **not** evaluate realistic compaction behavior.
Extra model requests, failed tools, unexpected responses, crashes, and timeouts
fail the run rather than becoming deceptively fast samples.

## Boundaries

| Measurement | What it includes |
|---|---|
| `prompt_to_request_ms` | Writing a JSON user message until the loopback server receives request headers. First turn includes process startup; later turns include any pending prior-turn finalization. |
| `response_to_turn_ms` | Server beginning its response write until the client observes the JSON `turn` event. Includes local delivery, decoding, and event-reader scheduling. |
| `prompt_to_turn_ms` | Entire JSON prompt-to-turn interval, including fixture work and local transport. |
| `tool_roundtrip_ms` | Tool response beginning at the fixture through arrival of the following model request, including tool execution and next-request preparation. |
| `shutdown_ms` | Last observed turn through process exit, including final save/drain. |

Graff emits its JSON turn event before the normal end-of-turn autosave. The
probe immediately sends the next prompt, making delayed readiness visible in
the next `prompt_to_request_ms`. A quick turn event alone is not proof that
all foreground work has finished. These are external protocol boundaries,
not exact internal spans or terminal paint timings.

The JSON output contains raw timing samples, message counts, request sizes,
binary SHA-256, platform, and per-history-position median/p95/max. It contains
no prompts, request bodies, credentials, transcripts, or local binary paths.
With three repeats, p95 is effectively the maximum: collect more repetitions
before treating it as a stable tail estimate.

## Comparing candidates

Keep immutable baseline and candidate binaries built with the same optimization
mode and run the same command against each. Alternate their order over multiple
rounds on an otherwise idle machine. Compare identical history positions,
payload sizes, request counts, and tool-step settings. Compare both latency and
request sizes; faster runs that silently lose history are not improvements.
The runner rejects a binary modified during measurement.

Keep outputs local. Do not paste raw measurements or environment details into
public tracker entries. This is deliberately separate from deterministic tier 1
checks: host wall-clock thresholds need calibration. Tier 2 remains the place
to assert behavioral correctness, including recovery and compaction.

## What transfers from fx

The [v0.0.10 release](https://github.com/vercel-labs/fx/releases/tag/v0.0.10)
attributes speed gains to two paths:

- [Background usage publication](https://github.com/vercel-labs/fx/pull/858)
  removes synchronous full-ledger processing from turn completion while retaining
  a synchronous checkpoint and final shutdown flush. Graff's pricing tally is
  in memory, and interactive session disk writes are already queued. Its session
  fingerprinting, transcript recording, and snapshot serialization still execute
  on the caller; these are candidates for profiling, not a proven bottleneck.
- [Credential freshness](https://github.com/vercel-labs/fx/pull/861) skips repeated
  OS secret-store reads for a short freshness window. Graff caches stored API
  keys, but login credentials have a separate pre-request refresh path. In
  particular, its login-file reread deliberately picks up an external login on
  the next request. A time-based cache changes that contract; measure the file
  path separately and retain root/child recovery and account checks before
  considering such a change. This loopback benchmark uses an environment key
  and therefore does not measure login-file or Keychain performance.

fx also runs [startup budgets and runtime/terminal benchmarks](https://github.com/vercel-labs/fx/blob/v0.0.10/.github/workflows/bench.yml).
The transferable practice is controlled fixtures, raw samples, explicit
measurement boundaries, and correctness gates. Their published speedup ratios
are workload-specific and are not predictions for graff.

Further coverage would need separate fixtures for resumed histories and large
session directories, login-file refresh, ACP/TUI presentation, cancellation,
and injected persistence failures. The current probe covers growing live JSON
sessions and optional tool loops; it does not establish those other contracts.

## Adopted optimization

Profiling the growing-history fixture identified repeated serialization into a
discard writer for context estimation. `context_tokens.serializedLen` now counts
JSON containers and escaped string lengths directly, retaining the standard
serializer where its formatting is needed. This preserves byte counts and
context policy while avoiding unnecessary formatting. See [ADR 0115](adr/0115-context-estimates-count-json-bytes.md).
Compare both payload kinds and the tool-loop fixture when changing this path.

`boot_prewarm` gives a one-shot's companion handshake 100 ms from launch
(1500 ms on Windows), including when project settings or `-w` defer launch
until the registry exists. Set `GRAFF_MCP_COMPANION_BOOT_MS` to adjust the
budget ([ADR 0339](adr/0339-a-one-shot-joins-the-companion-handshake-with-a-budget.md))
instead of awaiting it: a companion that spawns and never answers used to hold
`c_first_request` for 20.1 s, and ends up with no companion tools either way.
When the budget expires the attempt keeps running and merges into the registry
when it lands, so a warm companion's catalog is unchanged and a cold-and-slow
one can miss the first catalog. Measure it with `--companion` (a stub that
answers) and a second run of a stub that does not.

## Cold-start benchmark

`scripts/bench-startup.py` times process startup, from spawn to each ready
point. It is hermetic: every sample gets a fresh copy of a temporary HOME and
an empty non-git cwd (`--git-repo` uses a one-commit repo with no remote).
The child environment is scrubbed to `TMPDIR`, `TERM`, a minimal `PATH`
(system dirs plus git; no `codedb-pro`/`muonry` unless `--companion`), and
`GRAFF_NO_TELEMETRY`, `GRAFF_NO_UPDATE_CHECK`, `GRAFF_AUTO_ISOLATE=off`,
`GRAFF_FLEET=off`, `GRAFF_NO_SMOLIFY`, `GRAFF_LEARN_AUTO=off` and `NO_COLOR`.
`security` is a stub that answers "not found", so the Keychain is never read.
The only network traffic is to the loopback mock on port 1234, the `lmstudio`
provider's fixed URL (no environment override exists). The script waits up to
120 s for the port to be free. Each sample sends its own `LMSTUDIO_API_KEY`
token, so a POST from another client on that port is recognised by its bearer
and the sample is retried (`env.foreign_retries` counts them).

| Point | Ready when |
|---|---|
| `a_version`, `a_help` | `--version` / `--help` exits (n ≥ 100) |
| `b_repl_ready` | the REPL loop is reached with stdin=/dev/null: the first `final-save` stamp. This needs `GRAFF_SHUTDOWN_DEBUG=1`, the only debug env in the timing pass |
| `c_first_request` | `-p hi --model lmstudio`: the mock receives the first POST |
| `d_acp_initialize` | `graff acp`: the `initialize` response line on stdout, "handshake answered". graff can answer it during boot, before a session can be created, so it is not "ready". `_nokey` is the pre-auth path |
| `d_acp_session_usable` | `graff acp` with `initialize` and `session/new` written at spawn: the `session/new` response, "ACP session usable". This is the time a client waits before it can prompt |
| `d_acp_session_nomodel` | as `d_acp_session_usable` with no `--model` and no saved model: startup looks for every stored key |
| `b_repl_prompt` | the line REPL's first `›` prompt on a real PTY (colour on), then Ctrl-D; nothing is typed |
| `b_json_ready` | `--json` reaches its loop with stdin=/dev/null, marked like `b_repl_ready` |
| `floor` | `/usr/bin/true` and a compiled C hello, timed the same way |

```sh
zig build graff -Doptimize=ReleaseSafe -Dlearn=false
cp zig-out/bin/graff /tmp/graff-before        # immutable baseline
python3 scripts/bench-startup.py --graff /tmp/graff-before --out /tmp/before.json
# ...change, rebuild, then:
python3 scripts/bench-startup.py --out /tmp/after.json --compare /tmp/before.json \
  --budgets scripts/startup-budgets.json
python3 scripts/bench-startup.py --load /tmp/after.json --compare /tmp/before.json
```

The default is 3 warm-up rounds and 30 timed rounds. Points are interleaved, with
the order rotated each round, so drift is spread across all points. After the
timing pass, a `GRAFF_BOOT_DEBUG=1` pass records median per-phase ms
(`phases_ms`). A PATH-shim pass counts `git`, `security` and companion spawns
(`spawns`, `spawn_detail`) and fails the run if git fetches or adds a worktree.
Children are spawned with `os.posix_spawn`, so the timer adds about 1 ms of
interpreter cost, compared with about 2.7 ms for `subprocess`. Subtract
`floor.hello_ms.median` to get graff-only time; `--compare` prints this as
`net`. The `--budgets` gates are median/floor ratios plus exact spawn counts,
never absolute ms. `--env KEY=VALUE` adds knobs such as `GRAFF_NO_PLUGINS=1`.

On macOS, git resolves through `xcrun` to the real binary. The `/usr/bin/git`
shim costs 70–110 ms on its first call under each new HOME, and every sample has
a new HOME. Run-to-run medians move by about 5–15% with host load, and the floor
moves too, so compare `net` values and gate on ratios. For small deltas, run the
baseline and candidate binaries back to back, several times, in alternating
order. These numbers exclude user plugins, the companion handshake (unless
`--companion`), the update check, auto-isolation, cold model catalogs and real
Keychain latency. Each of those adds to startup on a real HOME.

## Boot plan and the tier-1 count ratchet

The phases a boot runs, what blocks each entry point, and what runs beside it
are one table, `src/boot_plan.zig`, proved safe to reorder by
`lean-proofs/Graff/BootPlan.lean` ([ADR 0381](adr/0381-boot-runs-a-proved-plan.md)).
The `boot` check in `scripts/eval-tier1.sh` runs `scripts/check-boot-plan.py`:
per entry point, the `GRAFF_BOOT_DEBUG` marks must be the plan's critical list,
and the mark and `security`/`git` spawn counts must not exceed `boot_baseline`
in `scripts/eval/tier1-manifest.json`. It counts; it never times. Use this
benchmark for wall time, and lower the baseline when a change removes work.
