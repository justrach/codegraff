# 0384. An expired ChatGPT sign-in is never sent

Status: accepted 2026-12-02. Builds on 0221, 0229 and 0253.

## Context

The ChatGPT sign-in (`chatgpt-new`) keeps its access token after a refused
renewal: `recordRefreshFailure` stores the refusal, clears a refresh token
the sign-in service calls unusable, and leaves the access token in place until it expires.
The design assumed that a request made with the token after that would be
answered with 401 `{"detail":{"error_code":"invalid_token"}}`. That answer
drives the existing recovery: the one forced refresh, ADR 0253's interactive
sign-in, and the "sign in again" text with ACP `auth_required` metadata.

The route no longer answers that way. An access token past `expires_at`
gets HTTP 400 with the message "Bad Request" and no error code, on the
inference request and on the model list. graff reported it as an unexpected
provider error ("try again shortly, or switch models"), `graff models` said
"the provider answered HTTP 400", a `-p` run failed, and nothing said to sign
in again.

## Decision

- The saved record decides. `oauth_chatgpt.lapse.of(record, now, known_dead)`
  is `live` (not past `expires_at`, or no expiry recorded), `unrenewed` (past
  it, but a refresh token remains and no final refusal is recorded), or
  `dead` (past it with no refresh token, a recorded refusal the sign-in service calls
  unusable or `account_mismatch`, or a refresh token this process saw
  refused). A transient refusal such as `temporarily_unavailable` keeps the
  record `unrenewed`.
- Before a request on a login-sourced `chatgpt-new` seat goes out, after the
  usual pre-send renewal had its chance, a record that is not `live` is not
  sent. The request goes where a transport 401 goes
  (`agent_request_quota.handle` with code `"401"`): the one forced refresh,
  ADR 0253's interactive sign-in for an interactive root session, then
  `ProviderAuthenticationFailed` with `reauth_required` metadata naming
  `graff login chatgpt-new`. If the refresh or the sign-in yields a new token,
  the request goes out with it. The line REPL and ACP both run this path.
- The terminal text says the sign-in expired. A `dead` record: "sign-in has
  expired: sign in again". An `unrenewed` record: "has expired and could not
  be renewed just now: try again shortly, or sign in again". Both keep the
  phrase clients read as signed out.
- The model list does not send a fetch for a non-`live` record either; `graff
  models` and `graff refresh` say the sign-in has expired instead of naming
  an HTTP status.
- On the wire, a rejection with no structured code on a login-sourced
  `chatgpt-new` seat whose record is past `expires_at` is treated as the
  authentication failure. Any structured code keeps its own meaning, other
  providers are unaffected, and on a `live` record a codeless 400 remains an
  ordinary request error.

## Consequences

An expired sign-in now ends in the sign-in prompt (or, interactively, the
browser sign-in) instead of a request the route was going to refuse, and a
headless run reports an authentication failure rather than a generic one.

The local clock decides expiry. A clock running ahead can stop a request
whose token the server would still accept, but only once renewal has also
failed, and the outcome is a sign-in prompt rather than a wrong answer.

Revisit if the route starts answering expired tokens with its 401 again: the
local check would then be redundant, though still cheaper than a round trip.
