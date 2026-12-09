# 0401. Responses rejections keep bounded attempt history

Status: accepted 2026-12-09.

## Context

A Responses stream can stall, reconnect, and then receive a terminal HTTP
rejection. Reporting only the last error hides the failed stream attempt; a
client cannot infer the earlier stall from generic text or JSON-RPC `-32603`.
The upstream rejection's cause may remain unknown.

## Decision

- Preserve request-local `stream_stalled` and `request_rejected` outcomes, in
  order, in typed ACP error detail for both negotiated v2 and v1 errors.
- Capture only the actual otherwise-unhandled HTTP 4xx status and a bounded,
  validated `x-request-id`. A valid body request ID takes precedence. WebSocket
  failures have no HTTP status unless one was actually received.
- Publish only allowlisted symbolic error code/type values. Do not log or send
  IDs, bodies, prompts, auth data or arbitrary headers to telemetry/traces.
- Do not replay deterministic 4xx responses through a generic transient retry.
  Keep recognized request-rebuild, context, authentication, quota and policy
  recovery paths unchanged.
- Use neutral copy for a stall followed by a rejection; do not assign an
  unproven upstream cause.

## Consequences

Clients can distinguish a stalled stream followed by a rejected reconnect from
an ordinary rejection without changing legacy error interpretation. Request
IDs remain local diagnostic join tokens, and missing wire evidence stays absent.
