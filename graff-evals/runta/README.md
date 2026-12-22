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
standard utilities and either `sha256sum` or `shasum`. On minimal images the
installer can use apt or apk to add curl and CA certificates if it has
package installation privileges. Otherwise, provide curl or wget and the
CA certificates in the image. The sandbox needs no Python, Git or Zig.

For a new build, change the download URL, SHA-256 and version together.
After updating the Gist, paste the new revision URL in Runta and run
**Check contract** again. A pinned URL continues to refer to the old files.

Runta supplies the provider and API key at runtime. A fresh task runs in its
own sandbox. Only the native ATIF file is requested as a dashboard artifact.
The file may contain task text, code, tool arguments and results. Inspect
artifacts for sensitive content before making any dashboard public.

Exit 75 means a transient failure during execution. Check the Exception tab
for the category and whether tools already ran. The launcher reports only
fixed labels and removes the temporary stderr log. Graff already retries
individual requests. Inspect any saved trajectory before replaying an
entire task, which can repeat tool actions and model costs.

## Offline check

Build the CLI and exercise the contract with scripted model replies.

```sh
zig build graff
uv run --python 3.12 graff-evals/runta/check.py
```

The check simulates a download with a local executable and rejects a
corrupt file. It runs both commands with a restricted PATH and checks
provider routing, reasoning replay across a tool call, output limits and
Harbor trajectory validation. It never launches a hosted evaluation.

See the [Runta contract reference](https://runta.com/docs/evaluations/agent-contract/)
and [Arena participation rules](https://arena.frontierharness.org/participate/).
