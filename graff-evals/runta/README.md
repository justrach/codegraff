# Run CodeGraff on Runta

Place just [contract.yaml](contract.yaml) and [run.sh](run.sh) at the root
of one GitHub Gist. Paste its revision URL into the custom harness field
and use **Check contract**. Never put a model key in either file.

Choose a Chat Completions provider in Runta and select Kimi K3
(`kimi-k3` or `moonshotai/Kimi-K3`). GLM-5.3-Flash also works with this
configuration. The launcher forwards the selected model ID unchanged,
sets the context window to 1,048,576 and requests up to 131,072 output
tokens. Use **max** effort for Arena. Start with **Smoke evaluation** and
check the trajectory before spending credits on a full evaluation.

## DeepSeek

In Runta, add a **Compatible API** provider, choose **OpenAI Chat Completions**
and enter the API key only in the provider form. For the
[direct API](https://api-docs.deepseek.com/), use `https://api.deepseek.com`
and `deepseek-flash`. For a gateway, use its own base URL, key and exact
model ID. The launcher accepts `DeepSeek-V4.1-Flash-1017` and
`DeepSeek-V4.1-Flash-1214` with or without a provider prefix.

Choose the saved provider in **New evaluation** and use the **Custom**
harness with the checked Gist. Check the [Arena rules](https://arena.frontierharness.org/participate/)
and the provider's current Flash version before a leaderboard run.
The launcher also accepts `deepseek-v4-pro` for separate experiments.

## Installation and artifacts

During installation, the shell launcher downloads the pinned
[Linux x86-64 build](https://github.com/justrach/codegraff/releases/tag/runta-0.302.74.115-4).
It checks the SHA-256 digest before executing the file, checks the version,
then moves the binary into the bundle. The task image needs a POSIX shell,
standard utilities and either `sha256sum` or `shasum`. Runta saves the
trajectory by invoking `python3` inside the task image. A missing interpreter
can cause exit 127 during collection even when Graff succeeds.

The installer checks Python's standard library separately from the HTTPS
download tools. It uses apt or apk to add missing dependencies. On images
without package installation privileges, provide Python 3, CA certificates
and either curl or wget. The launcher also tries to install `lsof` so Graff
can recognize listening services when a command has an unfamiliar name.
If unavailable, setup continues with a warning. An unrecognized service
can then hold the run open. The sandbox needs no Git or Zig.

If the sandbox sets `SSL_CERT_FILE`, the launcher requires an absolute path
to a readable, nonempty trust bundle. It passes this file to Graff as
`GRAFF_EXTRA_CA_CERTS` and selects the HTTP/1.1 client that loads those
roots. Certificate and hostname verification stay enabled. The launcher
leaves the system trust store unchanged.

For a new build, change the download URL, SHA-256 and version together.
After updating the Gist, paste the new revision URL in Runta and run
**Check contract** again. A pinned URL continues to refer to the old files.

Runta supplies the provider and API key at runtime. A fresh task runs in its
own sandbox. The required native ATIF file `trajectory.json` may contain
task text, code, tool arguments and results. Inspect
artifacts for sensitive content before making any dashboard public.

## Exit 143 and exit 2

The launcher reads the task with `-p --prompt-stdin`. Paths in the prompt
stay out of the command line, where a service cleanup command might match
the agent. The agent also receives guidance to use exact process IDs.
Exit 143 is consistent with SIGTERM. If the sender is recognized, its
program name appears in the Exception tab. An unknown sender does not
establish a timeout.

The launcher sets a 512 KiB limit for raw reasoning between tool calls.
The 24 KiB text and summary limits and repetition checks still apply.
For exit 2, the Exception tab reports `model_loop`, `unfinished_work` or
`output_length_exhausted` when the CLI emitted a matching final event.
The launcher never retries 143 or 2.

The launcher sets `GRAFF_WAIT_ON_YIELD=1`. When the model calls
`yield_turn` while a finite shell job is pending, Graff waits for the job
and passes its exit notice to the next model request. This includes commands
that exceeded the foreground wait. A handoff with no pending work still
ends the run with `unfinished_work`. See [ADR 0424](../../docs/adr/0424-one-shot-job-handoffs.md)
for the wait limits and exclusions.

In Harbor, open **Agent** and select `diagnostics.json` for the final
attempt's exit status, reason, signal sender when available, last stream
guard, call and tool counts, and duration when reported. `yield_calls`
counts all calls to `yield_turn`, including those that resumed. The last guard
can reflect a recovered attempt. Check `result_seen` before interpreting
an interrupted run. The optional report omits prompts, tool payloads,
provider messages and raw logs. It requires the launcher to survive
long enough to collect the result.

## Exit 75

Graff retries individual requests. If the first model call still fails with
exit 75, the launcher waits 30–40 seconds and starts Graff once more only
when the CLI events show no completed call or tool activity and the trajectory
contains only the initial user step. It skips recovery if the workspace had
pre-existing Graff state or the evidence is missing or inconsistent. A second
failure keeps its exit code. A retry can incur extra provider charges even
when the first attempt reported no usage.

Check the optional `recovery.txt` artifact for the initial failure category
and retry status. For a terminal error, see the Exception tab. These reports
use fixed labels. TLS retries use HTTPS over HTTP/1.1 and report whether
the runtime supplied an additional CA bundle. The launcher removes temporary
stderr and event logs on exit.

## Offline check

Build the CLI and exercise the contract with scripted model replies.

```sh
zig build graff
uv run --python 3.12 graff-evals/runta/check.py
python3 graff-evals/runta/check_progress.py --binary zig-out/bin/graff
python3 graff-evals/runta/check_tls.py --binary zig-out/bin/graff
```

The check simulates a download with a local executable and rejects a
corrupt file. It checks interpreter installation, provider routing, reasoning
replay, output limits and trajectory collection with a restricted PATH.
Scripted failures cover recovery before the first reply, refusal to repeat
tool work, persistent failures and authentication errors. No hosted evaluation
or provider key is needed. The HTTPS check uses the OpenSSL CLI and a temporary
CA to test trusted, untrusted and wrong-host connections on loopback.

See the [Runta contract reference](https://runta.com/docs/evaluations/agent-contract/)
and [Arena participation rules](https://arena.frontierharness.org/participate/).
