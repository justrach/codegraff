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

## Installation and artifacts

During installation, the shell launcher downloads the pinned
[Linux x86-64 build](https://github.com/justrach/codegraff/releases/tag/runta-b78ba23ff).
It checks the SHA-256 digest before executing the file, checks the version,
then moves the binary into the bundle. The task image needs a POSIX shell,
standard utilities and either `sha256sum` or `shasum`. Runta saves the
trajectory by invoking `python3` inside the task image. A missing interpreter
can cause exit 127 during collection even when Graff succeeds.

The installer checks Python's standard library separately from the HTTPS
download tools. It uses apt or apk to add missing dependencies. On images
without package installation privileges, provide Python 3, CA certificates
and either curl or wget. The sandbox needs no Git or Zig.

For a new build, change the download URL, SHA-256 and version together.
After updating the Gist, paste the new revision URL in Runta and run
**Check contract** again. A pinned URL continues to refer to the old files.

Runta supplies the provider and API key at runtime. A fresh task runs in its
own sandbox. The required native ATIF file `trajectory.json` may contain
task text, code, tool arguments and results. Inspect
artifacts for sensitive content before making any dashboard public.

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
use fixed labels. The launcher removes temporary stderr and event logs on exit.

## Offline check

Build the CLI and exercise the contract with scripted model replies.

```sh
zig build graff
uv run --python 3.12 graff-evals/runta/check.py
```

The check simulates a download with a local executable and rejects a
corrupt file. It checks interpreter installation, provider routing, reasoning
replay, output limits and trajectory collection with a restricted PATH.
Scripted failures cover recovery before the first reply, refusal to repeat
tool work, persistent failures and authentication errors. No hosted evaluation
or provider key is needed.

See the [Runta contract reference](https://runta.com/docs/evaluations/agent-contract/)
and [Arena participation rules](https://arena.frontierharness.org/participate/).
