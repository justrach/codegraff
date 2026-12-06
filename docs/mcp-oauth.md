# Remote MCP OAuth clients

Most remote MCP servers register graff as a client during `graff mcp login <name>`. Some providers require an app registered in advance. Configure that OAuth client only in the user-level file, `~/.codegraff/mcp.json`; project entries are deliberately not allowed to supply OAuth client pins or secrets.

```json
{
  "mcpServers": {
    "slack": {
      "url": "https://mcp.slack.com/mcp",
      "oauth": {
        "clientId": "YOUR_REGISTERED_APP_ID",
        "issuer": "https://mcp.slack.com",
        "tokenEndpoint": "https://slack.com/api/oauth.v2.user.access",
        "clientSecretEnv": "GRAFF_SLACK_CLIENT_SECRET",
        "redirectUri": "http://localhost:1456/callback",
        "scope": "channels:read channels:history users:read"
      }
    }
  }
}
```

Create and configure your own Slack app; Slack requires MCP clients to use an internal or Marketplace-published app. Add the exact redirect URI to that app, enable PKCE, and request only the scopes the tools you intend to use need. Never use another product's client ID or secret. Put the app secret in the named environment variable, not in JSON or command-line arguments:

```sh
export GRAFF_SLACK_CLIENT_SECRET='…'
graff mcp login slack
```

The configured issuer must exactly match the issuer advertised by the protected-resource metadata, and the token endpoint must exactly match the authorization-server metadata. The optional redirect is limited to `http://127.0.0.1:1456/callback` or `http://localhost:1456/callback`. An explicit scope is checked against advertised supported scopes when provided; graff does not infer a broad scope request from the server's full supported-scope list.

The app ID, endpoint pins, redirect and scope belong to the user-level MCP config. The secret is read only for an explicit login from the named environment variable, excluded from the browser child's environment, and stored only with the protected local OAuth credentials for token refresh. Secret values and OAuth settings are not included in MCP status/list output or the CodeGraff app's non-secret MCP sync projection. Each device must have its own secret environment variable and sign in locally. Project trust and startup consent still apply.

See [MCP configuration](../assets/skills/mcp-config.md) and [ADR 0390](adr/0390-mcp-pre-registered-oauth-clients.md).
