# CodeGraff × DeepSWE 1.1

## 1/7

332,239 tokens vs. 1,775,797. Same model, same two tasks, same 4,665 checks passed.

We compared four successful runs of graff, Pi Code and OpenCode on DeepSWE. The surprise came when we checked which tools graff actually used.

## 2/7

DeepSWE 1.1, Astra 6.3 at medium effort. We ran graff v0.302.74.114 and a dev build, Pi Code v1.10.0 and OpenCode v2.6.6.

FastAPI: add deprecation headers to responses.
HTTPX: parse multipart responses.

We picked one passing patch per task and configuration.

## 3/7

How many tokens did it take to get there?

332,239   graff + Fire hint
467,266   graff original
1,431,460   Pi Code
1,775,797   OpenCode

That's input and output across every request, including cached input. The two graff runs made 23 and 36 requests, respectively.

## 4/7

Estimated API cost and time for both tasks:

$2.91 in 5:27   graff + Fire hint
$4.05 in 6:53   graff original
$11.14 in 15:30   Pi Code
$13.15 in 11:50   OpenCode

OpenCode beat Pi Code on time, but Pi cost less. The hinted graff run was fastest and cheapest of the four.

## 5/7

Both graff builds had five native Firelang tools:

fgrep searches file contents
ffd finds files by name
fdu measures disk usage
fjq reads JSON
fawk extracts text columns

The hinted run used 28.9% fewer tokens than the original. Its only direct Fire call, fgrep, failed.

## 6/7

So we checked the same dev build with Fire switched off.

Both tasks passed. 281,795 tokens, 5:01, $2.53 estimated. That's fewer tokens than either graff run in the chart.

We can't credit the tools for the savings. The trace changed how we read the result.

## 7/7

We chose passes from separate batches, so this can't tell us how often each agent succeeds. Runs overlapped on different CPU architectures. Times include inference but exclude grading.

Video, charts and tool guide:
https://github.com/justrach/codegraff/tree/bench/deepswe-fire/benchmarks/deepswe-selected

---

## Posting notes · not part of the copy

Attach `DeepSWE-Fire-Tools.mp4` to post 1. Use the four portrait images in order for posts 2–5, or as a standalone carousel. The headings are optional. Suggested alt text:

- **2 · `01-checks.png`** — Four selected runs each passed 4,665 checks: 3,271 for FastAPI deprecation response headers and 1,394 for HTTPX multipart response parsing.
- **3 · `02-tokens.png`** — Stacked bars split token totals by task. Original graff used 467,266 tokens in 36 requests, graff with a Fire hint 332,239 in 23, Pi Code 1,431,460 in 80 and OpenCode 1,775,797 in 65.
- **4 · `03-frontier.png`** — Cost versus minutes for four selected passes. The graff development run with a Fire hint is the only point on this four-run frontier at $2.91 and 5:27. A separate Fire-off control came in at $2.53 and 5:01.
- **5 · `04-tools.png`** — Five native Firelang commands with examples: fgrep for text, ffd for filenames, fdu for disk usage, fjq for JSON and fawk for columns. Both graff builds offered all five. The hinted run made one direct call, which failed.

**Task IDs**: `fastapi-deprecation-response-headers` and `httpx-multipart-response-parsing`.

**Pricing**: USD per million tokens: $8 uncached input, $0.40 cached input, $40 output. Totals use unrounded per-request usage. The four-run chart excludes the separate Fire-off control in post 6.

[Video](DeepSWE-Fire-Tools.mp4?raw=true) · [Task checks](01-checks.png) · [Tokens](02-tokens.png) · [Pareto frontier](03-frontier.png) · [Tool guide](04-tools.png) · [Benchmark runner](../deepswe/README.md)
