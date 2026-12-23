# 0048. Model HTTP client recovery uses leased generations

Status: accepted 2026-08-31

## Context

Issue #691 captured launch-scoped `TlsInitializationFailed` storms: once
`std.http.Client.request` failed during TLS construction, six retries and every
later TUI turn reused the same client and failed until process restart. The
existing #177 connection poison cannot help because no `Request` exists yet.
The launch client is also shared with concurrent root, compaction, title,
recap, and subagent traffic, so deinitializing it in place would race users.

## Decision

Model HTTP constructors lease an active launch-level client generation. A
request-construction `TlsInitializationFailed` retires that generation and
publishes a prewarmed replacement under one mutex. Existing requests keep the
retired generation alive through reference-counted leases; later retries and
turns resolve the original launch pointer to the replacement. Owned retired
generations are deinitialized only after their final lease releases.

The original launch client is never reclaimed by the generation manager:
unrelated launch consumers still holding its pointer remain safe until normal
shutdown. All managed constructors wait for initial CA prewarm readiness, and
CA-prewarm plus request-construction failures leave distinct trace evidence.
Post-construction send/read failures retain #177's per-connection poison.

## Consequences

A recovered network can serve later root, synthetic, compaction, and child
model trajectories without replacing the process or durable session. Recovery
adds one mutex operation per model HTTP request and temporarily retains an old
client while requests from that generation are still in flight. WebSocket
transport remains independently managed; this record governs HTTP model calls.

## Amendment (2026-12-23): an empty certificate store is not an outage

A Linux host without the `ca-certificates` package has no root certificates.
`Certificate.Bundle.rescan` succeeds there with zero certificates, and every
handshake then fails as `TlsInitializationFailed`, so this recovery rotated
generations and spent the full construction ladder on a failure that waiting
cannot fix.

When the failed client had scanned the host and held no root certificates, and
the scan for its replacement also finds none, recovery reports `roots_missing`.
The request ends on that attempt with a message that names the package, exits
like any other permanent failure (`failed`, exit 1, not retryable), and does
not start auto-compaction. Both scans must agree: a client that had roots keeps
its retries, so a store replaced in the middle of a package upgrade is still a
temporary failure. The generation still rotates, so a session continues once
the certificates are installed, without a restart.

WSS dials check the same thing (`http_warm.ensureProcessCa`) and do not cache an
empty process bundle; ADR 0050's single scan applies to a store with
certificates in it. Windows is excluded, because std also verifies through the
OS there. A store that cannot be read or parsed is a different error and keeps
the ordinary transport retries.
