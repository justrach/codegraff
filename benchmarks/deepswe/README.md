# Live DeepSWE pilot

This is a small comparison of **agents**, not a model ranking or a microbenchmark of their tools. Each agent receives the upstream `instruction.md` verbatim. The two selected [DeepSWE 1.1 tasks](https://github.com/datacurve-ai/deep-swe/tree/0b9fabbb63b9104d678fe965e1632f2dd9eaa2ea/tasks) are `fastapi-deprecation-response-headers` and `httpx-multipart-response-parsing`. Both are Python library changes. No other tasks are sampled.

## Setup

Use a disposable host with Docker, Git, Python 3.9+ with `requests`, and a current signed-in Graff login with direct Responses access. **Live runs consume quota.** Only use trusted CLI binaries and upstream images. The CLI is auto-approved inside a container with no external network. A loopback bridge over `docker exec` sends model requests (including task text, history and tool outputs) through the host login. It never mounts the account or Docker socket. Do not put credentials, other projects or local configuration in the CLI directory. Raw terminal output, patches and reports are private by default; keep the scratch directory out of git.

```sh
export SWE_HOME="$PWD/.zig-cache/deepswe"
mkdir -p "$SWE_HOME/cli/bin"
git clone https://github.com/datacurve-ai/deep-swe.git "$SWE_HOME/suite"
git -C "$SWE_HOME/suite" switch --detach 0b9fabbb63b9104d678fe965e1632f2dd9eaa2ea
```

Place Linux amd64 executables `graff`, `pi`, `node`, `opencode` in `cli/bin` with their dependencies under `cli/`. Use a bundled Graff build. For example, the client baseline is Graff v0.302.74.114, Pi 1.9.0 with Node 24.10.0, and OpenCode 1.15.13. On **Linux x64** with npm:

```sh
(cd "$SWE_HOME/cli" && npm install --no-save --ignore-scripts node-linux-x64@24.10.0 @earendil-works/pi-coding-agent@1.9.0 opencode-linux-x64-baseline@1.15.13 && \
 cd bin && ln -s ../node_modules/node-linux-x64/bin/node node && \
 ln -s ../node_modules/.bin/pi pi && ln -s ../node_modules/opencode-linux-x64-baseline/bin/opencode opencode)
```

Use a single architecture when possible. On ARM Docker hosts, `SWE_ARM_OC=1` optionally mounts an ARM64 musl OpenCode `native/package/bin/opencode` and `native/{ld-musl-aarch64.so.1,libgcc_s.so.1,libstdc++.so.6}` under `SWE_HOME` from a compatible ARM64 Alpine image. This changes the CLI architecture, **not** the task image. Disclose any such fallback and any failed attempts separately.

## Run

Set `SWE_LOGIN` to the local login **name**, `SWE_MODEL` to the exact ID and `SWE_RATES` to six comma-separated positive USD-per-million prices. Supply fresh input, cached input and output in order, then the same three for requests above 272,000 input tokens. Use identical rates twice if there is no long-context tier. These are list equivalents, not subscription charges. Don't paste keys. Probe before starting the timed runs.

```sh
cd benchmarks/deepswe
python3 -B run.py probe check
python3 -B run.py run pilot
python3 -B run.py grade pilot
python3 -B report.py "$SWE_HOME/results/pilot"
```

Run `--task fastapi` or `--task httpx` for one task. The default clients are `graff pi opencode`. Pass the same `--clients` list to each command for other panels. Use a fresh tag for each repetition. Do not delete failures or pick the fastest run. Grade any committed patches even on nonzero CLI exit; report incomplete runs separately. The reporter rejects missing or inconsistent request costs, usage and grades. It writes `tasks.csv`, `totals.csv` and `report.md` after all cells validate.

**Fire experiment.** Set `SWE_BINARY` to a second executable name in `cli/bin` built with this branch's full Fire bundle. Run `--clients graff graff-off` to compare that binary with itself. Off sets `GRAFF_FIRE_TOOLS=0`, removing the kit, schemas and hint together. Run `--clients graff-directed` separately to explicitly request `ffd` and `fgrep` in the system instructions. This last arm is coached; never substitute it for the default. Direct tool proposals, successfully returned Graff trace events and indirect name mentions are different metrics. Neither a schema nor an argument mentioning a tool proves execution.

**Fire Code (optional, adapted Linux build).** The upstream agent kit is macOS-only. `build-fire.sh` builds the pinned v0.0.3.12 Fire sources and navigation tool for x86-64 Linux using a bootstrapped native Fire compiler (`FIREC`, tested with v0.0.3.11). Set `FIRE_REPO` to a local Firelang checkout containing that release and place the upstream `fire-tools-0.0.3.12-linux-x64.tar.gz` in `SWE_HOME`; the script checks its digest. Set `SWE_BUILDER` to a Debian bookworm amd64 Docker image with `build-essential libcjson-dev libcurl4-openssl-dev libssl-dev`. Use absolute paths.

```sh
sh build-fire.sh
python3 -B run.py probe check-fc --clients firecode
python3 -B run.py run pilot --clients firecode
python3 -B run.py grade pilot --clients firecode
python3 -B report.py "$SWE_HOME/results/pilot" --clients graff pi opencode firecode
```

The adapter translates Darwin file flags, stat layout, temporary files and process handling for these containers. It uses Fire's HTTP implementation, native utilities and Normal Build profile. No WebSockets or credential store: this arm uses the same streamed loopback relay, with no project cache key. It lifts the upstream 12-request ceiling to 65 for budget parity; the native 96-tool limit remains. Label this an adapted build, not the stock macOS CLI. Code Mode can invoke utilities internally without direct function calls.

## Reading a result

Each attempt starts from a fresh copy of the task's Linux image, checking the base commit, adding a `main` branch at that commit and ignoring `.graff/` scratch. Each has 2 CPUs, 4 GiB, 15 minutes, 65 requests and a cumulative 35k output-token stop checked **between** requests. These are local limits, not official DeepSWE limits. Grading runs the upstream verifier in a separate fresh copy, using only the committed binary diff against base. The CLI never sees the external verifier during the attempt. A successful process exit isn't a passing grade.

The relay uses stateless streaming, medium effort, normalizes system roles and removes incompatible sampling and storage options. Agents keep their own tools, system prompts, context strategies and subcalls. Sum all reported inputs (including cache reads) and outputs (including reasoning) once per request. CLI wall time includes inference and agent tests but not setup or grading. Cells may overlap by default; run one client at a time and alternate order for better timing estimates. The scope is two tasks, one attempt per cell. Report all outcomes and use more tasks and repetitions before claiming a general speedup or causal effect.
