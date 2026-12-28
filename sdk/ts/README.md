# @codegraff/sdk

TypeScript SDK for the [codegraff](https://github.com/justrach/codegraff)
agent: native subprocesses, managed-device replay, and experimental Worker-native
execution. Native protocol types are auto-generated from `graff --schema`.

## Choose an execution path

| Import | Where the agent runs | Tools and persistence |
|---|---|---|
| `@codegraff/sdk` / `@codegraff/sdk/acp` | Native child process | Native capabilities and saved conversations |
| `@codegraff/sdk/remote` / `@codegraff/sdk/managed` | Existing native execution device | Device-owned checkpoints and event replay; managed uses the account relay |
| `@codegraff/sdk/worker` | Shared Zig chat step inside a Worker via Wasm/JSPI | Explicit host tools; no durable conversation checkpoints or full CLI parity |
| `@codegraff/sdk/worker-sandbox` | HTTP client for remote OS execution | Adds sandbox capabilities to the Worker host; not another agent engine |

`@codegraff/sdk/otel` is the shared optional metadata-only trace exporter. Tracing
and sandbox cleanup do not add conversation durability to the Worker-native path.

## Install

```sh
npm install @codegraff/sdk
```

### Native binary included

npm installs the matching native `graff` executable through an optional platform
package, so a separate CLI install or `PATH` setup is not required on supported
macOS, Linux, and Windows arm64/x64 systems. Provider authentication is still
required through the normal environment variables or `graff login` credentials.

If optional dependencies are disabled, the SDK falls back to `graff` on `PATH`.
Development and custom builds can always set an explicit binary:

```ts
const graff = Graff.init({ binary: "./zig-out/bin/graff" });
```

## Quick start

```ts
import { Graff, runAgent } from "@codegraff/sdk";

// one-shot, streamed
for await (const ev of runAgent({ prompt: "summarize README.md", model: "gpt-5.5", yolo: true })) {
  if (ev.type === "text") process.stdout.write(ev.text);
  if (ev.type === "tool_call") console.log("→", ev.name, ev.input);
  if (ev.type === "turn") console.log("\ncost $", ev.cost_usd);
}

// long-lived, multi-turn session
const graff = Graff.init({ model: "claude-opus-4-8", yolo: true });
const session = graff.session();
console.log(await session.ask("what files are here?")); // returns final text
const result = await session.askResult("summarize the changes");
console.log(result.text, result.inputTokens, result.costUsd);
console.log(await session.review("review HEAD against main")); // isolated + read-only
for await (const ev of session.send("ask me a follow-up before continuing")) {
  if (ev.type === "ask_user") session.answer({ text: "continue", callId: ev.call_id });
}
await session.close();
```

`Graff.init` accepts `{ model, yolo, cwd, env, binary, systemPrompt,
maxToolCalls, maxModelCalls, dedupeToolCalls, args }`.
`model` may be a model name **or** a provider id (e.g. `"codex"`, `"moonshot"`).
Also exported: `MODELS` and `PROVIDERS`. `Harness` and `HarnessOptions` remain
deprecated aliases of `Graff` and `GraffOptions`.

## DeepSeek Coding Plan

Run `graff login` with your subscribed account, then select
`model: "codegraff/deepseek-v4.1-flash-1214"` in the native SDK. Leave client
tags enabled and `GRAFF_HOST_APP` unset so the SDK can identify itself.

The [$100 monthly plan](https://codegraff.com/coding-plan#deepseek) shares up to
2.4B tokens across the SDK and app: 2,052M cached input, 228M uncached input
and 120M output. The provider measures cache hits. Each request must fit all
three remaining limits; there is no paid overflow. Without a plan, regular
pay-as-you-go rates apply.

## Runtime controls and cancellation

Turns and acknowledged controls are serialized per session, so overlapping calls
cannot steal each other's events. `answer()` remains out-of-band so it can answer
an active `ask_user` prompt.

```ts
await session.setModel("codex", "gpt-5.6-luna");
await session.setEffort("high");
await session.compact();

const controller = new AbortController();
const pending = session.ask({ prompt: "long task", signal: controller.signal });
controller.abort(); // interrupts the active model/tool turn
await pending;      // rejects with the terminal cancellation error
```

`askResult()` returns final text plus context, token, cache, cost, and provider-call
usage. `ask()` remains the compatibility shorthand that returns only final text.
The same controls, abort behavior, structured results, and out-of-band answers are
available on `RemoteGraff`.

## Events

Both `runAgent` and `session.send` yield an `AsyncGenerator<Event>`:

- `text` — assistant text delta
- `tool_call` — the agent invoked a tool (`name`, `input`)
- `tool_result` — a tool returned
- `ask_user` — the agent needs input; answer it with `session.answer({ text, callId })`
- `turn` — turn finished; carries the final `text`, `context_tokens`, and `cost_usd`
- `error` — something went wrong

## Remote (edge runtimes)

Edge runtimes can't spawn a subprocess. Run `graff serve` somewhere and drive it
over HTTP with fetch + Web Streams (works on Cloudflare Workers, Deno, Bun,
browsers, Node >= 18):

```ts
import { RemoteGraff, runAgentRemote } from "@codegraff/sdk/remote";

for await (const ev of runAgentRemote({ url: "https://my-bridge.example", token, prompt: "summarize README.md" })) {
  if (ev.type === "text") console.log(ev.text);
}

const h = RemoteGraff.init({ url: "http://127.0.0.1:8787", token, yolo: true });
console.log(await h.ask("what files are here?"));
console.log(await h.ask({
  prompt: "read the code in this image",
  images: [
    { type: "image_url", url: "https://example.com/code.png" },
    { type: "image_base64", mediaType: "image/png", data: pngBase64 },
  ],
}));
await h.close();
```

`images` are native provider vision parts, not text pasted into the prompt.
They work on local `Graff` and edge-safe `RemoteGraff` turns and are
validated against the selected model and the 16-image/3.7 MB-per-image limits.

## Managed sessions and opt-in traces

The experimental `@codegraff/sdk/managed` client drives existing registered
execution devices through the account relay, with receipt/cursor-based replay
from another SDK process. `@codegraff/sdk/otel` adds optional content-free OTLP
export. See [the managed-session guide](./MANAGED.md) for a short example,
authentication, deployment requirements and explicit durability limits.

Both `ManagedGraff` and `createWorkerAgent()` accept `observe: exporter.observe`
from the same `createOtlpExporter()`. Flush explicitly after the turn (await it or
use the Worker's `ctx.waitUntil`). Observer failures cannot fail or hold a turn
open; no prompt, tool content or error body is exported.

For custom deployments or integrations, email **rach@standardharness.com**.

## Orchestration (#276): agent()/parallel()/pipeline(), budgets, resumable runs

`@codegraff/sdk/orchestrate` is a deterministic scripting layer on top of graff's
`subagent`/`workflow` tools/`agent_output`. Instead of asking the
root model to decide, on its own judgement, to fan out, the SDK drives those
tools programmatically:

```ts
import { agent, parallel, pipeline, Run } from "@codegraff/sdk/orchestrate";

// one subagent call
const r = await agent("summarize README.md", { agent: "researcher" });
console.log(r.ok, r.text, r.usage.contextTokens);

// parallel(): explicit barrier, a failed thunk resolves null (never rejects)
const reviews = await parallel([
  () => agent("review auth.ts for bugs", { agent: "reviewer" }),
  () => agent("review db.ts for bugs", { agent: "reviewer" }),
]);

// pipeline(): per-item flow, no barrier between an item's stages -- one
// slow file never blocks another file's later stages
const results = await pipeline(
  ["a.ts", "b.ts"],
  async (_prev, file) => agent(`refactor ${file}`, { isolation: "worktree" }),
  async (prev, file) => agent(`review this diff for ${file}:\n${(prev as any).text}`),
);
```

A `Run` adds a token-aware budget and a JSONL journal + prefix-resume so a
re-invoked script skips unchanged calls and goes live from the first
divergence:

```ts
const run = new Run({ budget: { maxTokens: 200_000 } });
await run.agent("step one");
await run.agent("step two");
console.log(run.budget.spent(), run.budget.remaining());

// later / after a crash: replay unchanged calls, run only what diverged
const resumed = new Run({ resumeFrom: run.journalPath });
await resumed.agent("step one"); // cached, no process spawned
```

See `orchestrate.ts`'s file header for the exact journal format and the
concurrency/determinism guarantees (and their documented edges) for
`parallel()`/`pipeline()`.

## ACP (`graff acp`)

A host that wants ACP v1 `session/update`s (thought / tool_call / text), not
`--json` events, should spawn `graff acp` instead of `Graff`.
`@codegraff/sdk/acp` is the spawn plus JSON-RPC write/read:

```ts
import { acp } from "@codegraff/sdk/acp";

const session = await acp({ model: "gpt-5.5" });
session.onUpdate((update) => console.log(update.sessionUpdate));
const { stopReason, updates } = await session.prompt("hello");
console.log(stopReason, updates.length);
await session.close();
```

`spawnAcp()` skips the `initialize` → `session/new` handshake. Recipe, method
names, `--no-local-tools`, and license: [Embedding graff](../../docs/embedding.md).

Same-process (no child): `@codegraff/sdk/embed` `createGraffAgent()` loads
`graff-core.wasm` (`zig build wasm-core`). First-slice turn is `echo:`.

Experimental Worker-native model/tool turns: `@codegraff/sdk/worker`
`createWorkerAgent()` accepts a statically bundled `graff-worker.wasm`
(`zig build wasm-worker`). It shares Graff's native chat step and uses JSPI for
host HTTP/tools, without a native proxy. Chat Completions only; no shell,
durable sessions or full CLI parity yet. See the
[cf/workerd example](../../examples/workers-engine/README.md).

Remote shell capability: `@codegraff/sdk/worker-sandbox` accesses existing
Codegraff cloud VMs without Node APIs. The
[Durable Object sandbox example](../../examples/workers-sandbox/README.md)
keeps model/tool orchestration in the Worker and verifies a repair inside a
disposable VM. Its live test is opt-in and incurs model/sandbox charges.

## Links

- Repository: <https://github.com/justrach/codegraff>
- Embedding graff: <https://github.com/justrach/codegraff/blob/main/docs/embedding.md>
- This package (npm): <https://www.npmjs.com/package/@codegraff/sdk>
- Python sibling (PyPI): <https://pypi.org/project/codegraff/>

## License

BSD-3-Clause
