# 0409. Change protocol on an admitted upload retry

Status: accepted

## Context

After an HTTP/2 `PROTOCOL_ERROR` reset during upload on a fresh connection, dialing the same protocol on every attempt can exhaust the entire retry budget without a response (#1730). A new connection alone has already failed. There is no evidence that history should be discarded or that every request to this origin needs a different protocol.

## Decision

Return the ambiguous failure to request policy (ADR 0183). Only if that policy permits a retry, use HTTP/1.1 over TLS for the same request body. Keep the origin, authentication, backoff, cancellation, unknown usage accounting and attempt ceiling (ADR 0355). Never mark the host HTTP/1-only. Leave other reset codes, response-stage failures and the no-resend policy unchanged.

## Consequences

A retry can still repeat remote work if the peer processed a failed attempt. No extra attempt is added. This cannot repair a DNS outage or a service that fails on both protocols. `scripts/test-http2-upload-retry.py` exercises both protocols against one local TLS peer.
