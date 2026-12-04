# 0390. Pre-registered MCP OAuth clients are device-local user configuration

Status: accepted 2026-12-03

## Context

OAuth-capable MCP services normally expose dynamic client registration, but some providers require an existing vendor-approved app and confidential client secret. A secret embedded in project configuration could be committed or synced to other machines, and accepting arbitrary project endpoint pins would let an untrusted project direct credentials to an attacker-controlled server. ADR 0211 keeps OAuth credentials on each device and applies the ordinary MCP trust gate.

## Decision

- Allow explicit pre-registered OAuth client settings only on the winning user-level remote MCP entry. A project entry that shadows a global entry cannot inherit its pins or secret environment variable.
- Pin the configured issuer and token endpoint to the values discovered from the protected resource and authorization server. HTTPS is required. Only the two fixed loopback callback forms on port 1456 are allowed.
- Keep the client ID, secret variable name, redirect, and optional scope in `~/.codegraff/mcp.json`; the secret value is read from that environment variable only for explicit login. Never accept a literal secret, print it, or send it to a browser child process.
- Use the advertised token authentication method when metadata provides one; implement only `none` and `client_secret_post`. An explicit scope is validated against the provider's advertised supported scopes when available. Preserve S256 PKCE, OAuth state, exact resource audience binding, HTTPS/no-redirect rules, and private atomic local credential persistence.
- Dynamic registration remains the default when no pre-registered client is configured. A missing DCR endpoint is an actionable configuration error, not a reason to weaken trust or prompt for unpinned credentials.

## Consequences

Providers that require pre-registration can be used without putting a secret in a project or shared service. Each device needs local secret provisioning and its own sign-in. The MCP transport URL remains distinct from the OAuth audience identifier, and client-specific pins are intentionally excluded from project entries and non-secret cross-device sync. Custom OAuth methods and arbitrary redirect URLs remain unsupported.
