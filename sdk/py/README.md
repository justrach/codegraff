# codegraff

Python client for the [codegraff](https://github.com/justrach/codegraff) agent.
It drives the `graff` binary over its `--json` stdio protocol, with constants
auto-generated from `graff --schema`.

## Install

```sh
pip install codegraff
```

> **Note the package / module name mismatch:** the PyPI package is `codegraff`,
> but the importable module is `harness_sdk`:
>
> ```python
> from harness_sdk import Graff
> ```

### Prerequisite: the `graff` binary

The SDK spawns the `graff` binary as a subprocess, so it must be installed:

```sh
curl -fsSL https://github.com/justrach/codegraff/releases/latest/download/install.sh | sh
```

If `graff` isn't on your `PATH`, point at it explicitly with the `binary`
argument (`Graff(binary="./zig-out/bin/graff")`).

## Quick start

```python
from harness_sdk import Graff

with Graff(yolo=True, model="gpt-5.5") as h:
    # one-shot: ask() returns just the final text
    print(h.ask("what is 2+2?"))

    # streamed: chat() iterates event dicts
    for ev in h.chat("read foo.txt"):
        print(ev["type"], ev)

    # isolated review: fresh context, local reads only, no edits/delegation/workflows
    print(h.review("review HEAD against main"))

# replace or extend the system prompt
with Graff(yolo=True, system_prompt="You are a code-review bot. Only report bugs.") as bot:
    print(bot.ask("review main.py"))
```

`Graff` accepts `yolo`, `model`, `cwd`, `system_prompt`, `binary`, and more.
`Harness` remains a deprecated alias.
`model` may be a model name **or** a provider id (e.g. `"codex"`, `"moonshot"`).
Also exported: `MODELS` and `PROVIDERS`.

## Events

`chat()` yields event dicts, each with a `type`:

- `text` — assistant text delta
- `tool_call` — the agent invoked a tool (`name`, `input`)
- `tool_result` — a tool returned
- `ask_user` — the agent needs input; answer it with the `call_id`
- `turn` — turn finished; carries the final text, `context_tokens`, and `cost_usd`
- `error` — something went wrong

## Remote (no local binary)

Edge / serverless runtimes can't spawn a subprocess. Run `graff serve` somewhere
and drive it over HTTP (stdlib `urllib` only):

```python
import base64
from pathlib import Path
from harness_sdk import RemoteGraff

with RemoteGraff("http://127.0.0.1:8787", token="...", yolo=True) as h:
    print(h.ask("what is 2+2?"))
    png = base64.b64encode(Path("code.png").read_bytes()).decode()
    print(h.ask("read the code in this image", images=[
        {"type": "image_base64", "media_type": "image/png", "data": png},
    ]))
```

Remote images ride native provider vision blocks. Use `image_url` with an
HTTP(S) `url`, or `image_base64` with `media_type` and `data`; they are never
flattened into prompt text.

## Links

- Repository: <https://github.com/justrach/codegraff>
- This package (PyPI): <https://pypi.org/project/codegraff/>
- TypeScript sibling (npm): <https://www.npmjs.com/package/@codegraff/sdk>

## License

BSD-3-Clause
