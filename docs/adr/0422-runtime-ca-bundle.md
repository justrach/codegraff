# 0422. Load runtime roots with the shared HTTP client

## Context

Some Linux sandboxes supply a trust bundle outside the fixed paths Zig
scans. A downloader can use that bundle successfully while every model
request fails during the TLS handshake. A client restart repeats the same
certificate lookup.

## Decision

An operator can set `GRAFF_EXTRA_CA_CERTS` to an absolute PEM file path.
The shared HTTP/1.1 client loads it alongside the system roots at startup
and on each replacement under [ADR 0048](0048-model-http-client-recovery-uses-generations.md).
The evaluation launcher maps the runtime's `SSL_CERT_FILE` to this option
and selects HTTP/1.1. The independent HTTP/2 and WebSocket transports
keep their existing trust stores.

## Consequences

The file must come from a trusted launcher and remain under its control
throughout the run. A relative path would allow the working directory to
choose the trust roots. Hostname and chain verification remain mandatory.
The process does not install any certificates on the host.
