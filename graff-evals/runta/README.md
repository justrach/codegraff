# Run CodeGraff on Runta

Place just [contract.yaml](contract.yaml) and [run.py](run.py) at the root
of one GitHub Gist. Paste its revision URL into the custom harness field
and use **Check contract**. Never put a model key in either file.

Choose a Chat Completions provider in Runta and select Kimi K3
(`kimi-k3` or `moonshotai/Kimi-K3`). GLM-5.3-Flash also works with this
configuration. The launcher forwards the selected model ID unchanged,
sets the context window to 1,048,576 and requests up to 131,072 output
tokens. Use **max** effort for Arena. Start with **Smoke evaluation** and
check the trajectory before spending credits on a full evaluation.

## Installation and artifacts

The sandbox needs Git, Python 3 with the tarfile data filter, and CA
certificates. The install step fetches the pinned Graff revision and uses
its checksum-verified Zig installer. Building from source takes extra time
and disk space during setup. This revision includes per-route output limits,
literal task arguments and native ATIF support. The earlier stable binary
uses a 16,000-token reply limit on this route.

Runta supplies the provider and API key at runtime. A fresh task runs in its
own sandbox. Only the native ATIF file is requested as a dashboard artifact.
The file may contain task text, code, tool arguments and results. Inspect
artifacts for sensitive content before making any dashboard public.

## Offline check

Build the CLI and exercise the contract with scripted model replies.

```sh
zig build graff
uv run --python 3.12 graff-evals/runta/check.py
```

The check uses a local executable in place of the network install. It tests
provider routing, reasoning replay across a tool call, output limits and
Harbor trajectory validation. It never launches a hosted evaluation.

See the [Runta contract reference](https://runta.com/docs/evaluations/agent-contract/)
and [Arena participation rules](https://arena.frontierharness.org/participate/).
