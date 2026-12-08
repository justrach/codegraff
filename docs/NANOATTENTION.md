# Native nanoattention (Flint & Qwen4-35B-A3B)

Codegraff can route `nanoattention/flint` and `nanoattention/qwen4-35b-a3b`
(with optional DFlash2 speculative decoding) as built-in local models on Apple
Silicon. The native Zig/Metal `nano` / Flint runtime and compatible checkpoints
must already be installed separately; Codegraff does not download, bundle, or
update either.

Set `NANOATTENTION_API_KEY` to the runtime's local API token (for a tokenless
local runtime, use a non-empty placeholder). The default endpoint is
`http://127.0.0.1:8080/v1/chat/completions`. To use another port, set
`GRAFF_NANOATTENTION_URL` to an HTTP loopback URL ending in
`/v1/chat/completions`; the corresponding `/v1/models` catalog is discovered
on that same host and port. Non-loopback endpoints are rejected.

Set `GRAFF_CONTEXT` to the runtime's configured context capacity. The default
provider rows for both `flint` and `qwen4-35b-a3b` use 32,768 tokens; an
explicit value tells Codegraff how much KV cache the running local server
actually supports (for example `65536` or `131072`). Do not set it higher than
the server's configured capacity. Start with `graff --model nanoattention/flint`
or `graff --model nanoattention/qwen4-35b-a3b`.

This provider uses OpenAI-compatible chat requests with `reasoning_effort`
(`off`, `low` default, `high`, `xhigh`) and falls back automatically without it
if a local runtime rejects the parameter, without sending temperature or top-p
sampling controls. Missing local credentials fail closed; there is no cloud
fallback. The provider integration supplies routing and catalog discovery only,
not inference itself.
