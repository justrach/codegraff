# Benchmarks

Reproducible head-to-head of **graff** vs **Claude Code** vs **Codex**, behind the
numbers in the main README's [same-model table](../README.md#same-model-fewer-tokens).

These are small, honest benchmarks (a few read-only code questions on one
machine), not a leaderboard. Run them yourself. Your numbers will vary with the
task, the model, and the network.

The 12-PR live harness board (graff / grok / OpenCode / Pi / exo on
grok-4.6 SuperGrok) is
[graff-live-12-report.html](graff-live-12-report.html) plus
[artifacts/graff-evals-live/RECEIPT.md](../artifacts/graff-evals-live/RECEIPT.md).

graff against the Codex app server and pi on the same model and ChatGPT account
(21 coding and MCP tasks, every run's data) is
[evals/graff-vs-codex-app-server/RESULTS.md](../evals/graff-vs-codex-app-server/RESULTS.md),
graff against Claude Code, OpenCode 2 and pi on one model through the Codegraff
gateway is [evals/graff-vs-claude-code/RESULTS.md](../evals/graff-vs-claude-code/RESULTS.md)
(an earlier run without Claude Code:
[evals/graff-vs-opencode-and-pi/RESULTS.md](../evals/graff-vs-opencode-and-pi/RESULTS.md)).
The same 21 tasks against the Grok CLI on the same SuperGrok account are
[evals/graff-vs-grok-cli/RESULTS.md](../evals/graff-vs-grok-cli/RESULTS.md),
and what both mean for an engineering budget is
[evals/enterprise-cost.md](../evals/enterprise-cost.md).

## Prerequisites

- `graff`, `claude`, and `codex` on your PATH, each authenticated.
- For `latency.py`, graff needs the Codex CLI's sign-in (`codex login`, read from
  `~/.codex/auth.json`) so that `graff --model codex` hits the same ChatGPT
  endpoint as `codex exec` (no gateway). `graff login codex` now runs the
  ChatGPT sign-in for open-source apps (ADR 0229).
- macOS for `memory.py` (it uses BSD `/usr/bin/time -l`).
- Python 3.

## Benchmarking Graff

```sh
graff benchmark
graff benchmark --rounds 12 --json > before.json
# After changing builds on the same machine:
graff benchmark --rounds 12 --compare before.json
```

The full CLI embeds a benchmark requiring Python 3.9+, not a source checkout.
It creates a temporary home, synthetic data and a scripted model on an ephemeral
loopback port. It does not send prompts to a provider. Each startup sample is a
new process: `fresh` has an empty home and `warm` reuses it. Neither flushes the
OS disk cache. The two times are spawn to first parsed request and spawn to exit
for a short, tool-free answer.

The task runs fixed calls in sequence, once through the host shell and once
through direct Fire tools. Pair order alternates after two warmups. `Task (wall)`
includes a fresh process, the entire scripted conversation and shutdown. Tool
medians use Graff's whole-millisecond events. A zero is below the timer's
resolution, not an infinite speedup. Each answer must also reach the next
request intact. Result bytes exclude arguments, schema and transcript overhead;
the 4-byte token approximation is not provider usage. This measures execution,
not how often a live model would choose each tool.

Comparisons use installed POSIX tools (`grep`, `fd`, `du`, `jq`, `awk`); missing
pairs are omitted. Windows only reports startup. An unbundled build or an
existing `GRAFF_FIRE_TOOLS` setting gives host-only results. For a bundled build
from a Graff shell, use `env -u GRAFF_FIRE_TOOLS ./zig-out/bin/graff benchmark`
to test the binary's own verified kit rather than inheriting an override.
Compare the same build mode, platform, tool set and workload. JSON reports
contain samples and medians; `--compare` adds signed changes from the baseline.

## Firelang shell tools (offline)

Use a trusted **native** [Fire tools kit](https://github.com/justrach/firelang/tree/main/examples/tools)
for macOS or Linux. Use v0.0.3.11 or newer for native kits on all six targets. After building or verifying the kit, run from this repository with `grep`,
`rg`, `fd`, `du`, `jq` and `awk` installed:

```sh
kit=./tools
zig build -Doptimize=ReleaseFast
python3 benchmarks/fire_graff.py "$kit" --rounds 12
GRAFF_FIRE_TOOLS="$kit" ./zig-out/bin/graff
```

`fire_graff.py` uses a loopback scripted model and `graff --json --yolo` in a
temporary workspace. Each session runs a pair of fixed calls in alternating
order against copies of tracked Zig sources and the behavior eval JSONL.
Use `--graff PATH` to select a different build. The suite checks results and
error status against a separate host run, including the expected grep miss.
Only recursive and filename results ignore line order. Native `read_file` is
a control on LF-terminated text, with its own line-number formatting.

Time is Graff's `tool_call_finished.ms` (whole milliseconds), not session
startup or model latency. Speedup divides the host median by the Fire median
after two warmup pairs. Wins count strictly faster pairs. To measure just
`/bin/sh -c` with larger output sets, run `python3 benchmarks/fire_tools.py
"$kit"`. Neither suite tests ignore rules or a live model's tool selection.

Run `python3 benchmarks/fire_tokens.py "$kit"` with `tiktoken` and a cached
`cl100k_base` encoding to compare broad and focused calls through the same
loopback model. It counts command arguments and returned text in the next
request, not billing, hidden reasoning or the fixed prompt. Both host and
Fire tools can reduce output: use `-F -c` for a literal count, a selective filename
glob for a subset, or `-r .id` for IDs. Only narrow the output when those
values answer the question; a faster binary alone does not reduce tokens.

### Test a local native bundle

For a trusted local archive, `--local-archive` works offline for all six release
targets. It checks the kit layout and checksums, not provenance, and writes to
a separate test cache. It never changes the pins used by `build-release.py`.
For example, on x86-64 Linux:

```sh
bundle=$(python3 scripts/release_fire.py x86_64-linux --local-archive /path/to/kit.tar.gz) &&
  zig build -Dtarget=x86_64-linux -Dfire-bundle="$bundle" &&
  python3 scripts/test-bundled-fire.py zig-out/bin/graff
```

Use a `.tar.gz` (`.zip` on Windows) containing `fire-tools-VERSION-OS-CPU/`
with `fgrep`, `ffd`, `fdu`, `fjq`, `fawk` (add `.exe` on Windows), `LICENSE`,
`VERSION` and `SHA256SUMS`. CPU is `arm64` or `x64`. The loopback smoke test
runs on macOS and Linux with a matching host binary.

## What each script measures

| Script | Measures | Result we got |
| --- | --- | --- |
| `cost.py` | USD per task (each tool's own usage, [gateway prices](https://codegraff.com/docs/models)) | graff/deepseek-v4-pro **$0.022** vs Claude Code/Opus-4.8 **$0.51** vs Codex/gpt-5.5 **$0.42** |
| `memory.py` | Peak RSS + CPU (`/usr/bin/time -l`) | graff **~25 MB** floor vs Node **~410 MB** vs Rust **~206 MB** |
| `latency.py` | One-shot turn latency, same gpt-5.5 endpoint, concurrent pairs | graff **4.4 s** vs codex **8.9 s** (one-shot only) |
| `memory_session.py` | RSS-vs-turn slope plus session/scratch arena capacity for ONE persistent `--json` session (the #124 leak detector; `memory.py` is one-shot peak RSS and structurally blind to per-turn growth) | flat slope after warmup = no per-turn leak |
| `model_shape.py` | Correctness, quality-diversity, latency, tool/model calls, and routing for configurable Sol-root worker shapes | writes a local correctness-first paired report; no default promotion |

```sh
python3 benchmarks/cost.py
python3 benchmarks/memory.py
python3 benchmarks/latency.py 8
python3 benchmarks/memory_session.py 50   # N turns, one persistent session
python3 benchmarks/model_shape.py --graff zig-out/bin/graff --repetitions 1
```

`memory_session.py` drives and samples one turn at a time so the child remains
alive at every RSS sample. Set `GRAFF_BENCH_MODEL` to test a model other than
`deepseek-v4-pro`; the script enables `GRAFF_MEM_DEBUG` itself and prints both
arena capacities beside process RSS.

Tasks live in `tasks.py` (edit to test other work).

### Root/worker model shapes

`model_shape.py` creates disposable synthetic repositories and runs paired arms
with the same `gpt-5.6-sol` root. Its defaults remain:

- `all-sol`: both direct workers also use Sol;
- `sol-terra`: both direct workers use `gpt-5.6-terra`.

Every run must produce exactly two correctly routed child trajectory nodes.
Visible tests provide normal agent feedback, while held-back cases grade the
finished workspace afterward. The report selects correctness first and total
tool economy second. It also builds a small QD archive whose cells are declared
task niches: QD score sums each niche elite's normalized correctness, qualified
coverage counts fully correct/valid cells, and tool calls then wall time break
fitness ties. Promotion stays manual until at least 20 independent task pairs
are present. One repetition is therefore a smoke/effect-size check; seven
repetitions across the three core fixtures provide 21 pairs:

```sh
python3 benchmarks/model_shape.py \
  --graff zig-out/bin/graff \
  --repetitions 7 \
  --output-root /path/to/results
```

To compare Sol workers with explicitly consented Kimi K3 workers on the three
frontend niches (responsive layout, accessible interaction, and form state):

```sh
python3 benchmarks/model_shape.py \
  --graff zig-out/bin/graff \
  --task-set frontend \
  --worker codex:gpt-5.6-sol \
  --worker kimi:k3 \
  --output-root /path/to/results
```

The runner disables external telemetry, behavioral upload, fleet sharing,
Smolify, and optional companion tools. Only synthetic fixture content reaches
the selected provider accounts. Operational traces and the JSON report stay
inside the output directory.

## Honest caveats (please read)

- **Cost is model freedom, not token savings.** On the *same* model, graff and
  Codex use comparable tokens (graff is leaner on single-tool lookups, heavier on
  multi-tool tasks because it makes more tool-calling rounds, each re-sending
  cached context). graff is cheaper because it can run a cheap capable model where
  Claude Code is Claude-only and Codex is GPT-only.
- **Speed is a one-shot win.** `latency.py` measures cold-start `-p` / `exec`
  invocations, where graff's tiny Zig startup beats Codex's heavier per-call
  launch. In a long interactive session this amortizes and turns are model-bound.
- **Memory is task-dependent.** graff's RSS grows with how much code it reads into
  context, so the floor (~25 MB) is the headline, not a fixed number. Growth over
  a long session (independent of what is read) is a leak; `memory_session.py`
  measures exactly that slope per turn.
- `cost.py` omits graff on `gpt-5.5`: the codegraff gateway alias is not in graff's
  local price table, so graff reports `$0` for it (deepseek/glm price fine).
