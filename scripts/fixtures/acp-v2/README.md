# ACP v2 subprocess fixtures

`schema.json` is the unmodified, stable-wire asset from the public ACP
[`schema-v2.0.0-beta.4` release](https://github.com/agentclientprotocol/agent-client-protocol/releases/tag/schema-v2.0.0-beta.4)
(tag object `adb474a1896966f1289bbbe166f033a78dcaa411`). It is distributed under
the accompanying Apache-2.0 `LICENSE` from that tag.

```sh
curl -fL https://github.com/agentclientprotocol/agent-client-protocol/releases/download/schema-v2.0.0-beta.4/schema.json -o schema.json
printf '86dae71cce55d412b927383cb3838ea560bdbf683ea8903bede75785fc79c494  schema.json\n' | shasum -a 256 -c
```

The standard-library wire fixture checks the SHA-256 and uses the artifact's
`x-methods` and `$defs` for the request, response, and update shapes it exercises.
Ordering, deduplication, and replay identity are separate behavioral checks. It
is not a general JSON Schema validator or a substitute for the upstream TCK.

Run `python3 scripts/test-acp-v2-workers.py zig-out/bin/graff` for the live worker cases. They use a disposable home and a loopback provider, not a live subscription.
