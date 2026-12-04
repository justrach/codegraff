#!/usr/bin/env python3
"""CLI checks for pre-registered OAuth config; the live probe stops pre-consent."""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import parse_qs, urlparse


def config(secret_env=True):
    oauth = {
        "clientId": "TEST_APP_ID",
        "issuer": "https://mcp.slack.com",
        "tokenEndpoint": "https://slack.com/api/oauth.v2.user.access",
        "redirectUri": "http://localhost:1456/callback",
        "scope": "channels:read users:read",
    }
    if secret_env:
        oauth["clientSecretEnv"] = "GRAFF_TEST_CLIENT_SECRET"
    return {"mcpServers": {"slack": {"url": "https://mcp.slack.com/mcp", "oauth": oauth}}}


def run(binary, cwd, home, env):
    return subprocess.run([binary, "mcp", "login", "slack"], cwd=cwd, env=env,
                          text=True, capture_output=True, timeout=45)


def main():
    args = [arg for arg in sys.argv[1:] if arg != "--negative-only"]
    negative_only = "--negative-only" in sys.argv[1:]
    binary = str(Path(args[0] if args else "zig-out/bin/graff").resolve())
    with tempfile.TemporaryDirectory(prefix="graff-mcp-oauth-") as root:
        root = Path(root)
        home, project = root / "home", root / "project"
        home.mkdir()
        project.mkdir()
        base_env = {"PATH": os.environ.get("PATH", ""), "HOME": str(home),
                    "GRAFF_NO_BROWSER": "1", "GRAFF_NO_TELEMETRY": "1",
                    "GRAFF_FLEET": "off", "GRAFF_NO_SMOLIFY": "1"}
        global_dir = home / ".codegraff"
        global_dir.mkdir()
        global_file = global_dir / "mcp.json"
        global_file.write_text(json.dumps(config()), encoding="utf-8")

        (project / ".mcp.json").write_text(json.dumps(config()), encoding="utf-8")
        project_env = dict(base_env, GRAFF_TEST_CLIENT_SECRET="dummy-not-a-real-secret")
        result = run(binary, project, home, project_env)
        output = result.stdout + result.stderr
        assert result.returncode != 0 and "user-level MCP config" in output, output
        assert "dummy-not-a-real-secret" not in output

        (project / ".mcp.json").write_text('{"mcpServers":{}}', encoding="utf-8")
        missing = run(binary, project, home, base_env)
        assert missing.returncode != 0 and "GRAFF_TEST_CLIENT_SECRET" in (missing.stdout + missing.stderr)
        if negative_only:
            print("MCP OAuth CLI: project pin rejected; missing secret rejected")
            return

        env = dict(base_env, GRAFF_TEST_CLIENT_SECRET="dummy-not-a-real-secret")
        proc = subprocess.Popen([binary, "mcp", "login", "slack"], cwd=project, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, bufsize=1)
        try:
            try:
                output = proc.communicate(timeout=12)[0]
            except subprocess.TimeoutExpired:
                proc.terminate()
                output = proc.communicate(timeout=5)[0]
            assert "Waiting for the callback" in output, output
            assert "DynamicRegistrationUnsupported" not in output and "Registering slack" not in output, output
            assert "dummy-not-a-real-secret" not in output
            auth_line = next(line for line in output.splitlines() if line.startswith("https://slack.com/"))
            query = parse_qs(urlparse(auth_line).query)
            assert query.get("client_id") == ["TEST_APP_ID"], query
            assert query.get("resource") == ["https://mcp.slack.com"], query
            assert query.get("redirect_uri") == ["http://localhost:1456/callback"], query
            assert query.get("scope") == ["channels:read users:read"], query
            assert query.get("code_challenge_method") == ["S256"], query
            assert query.get("state"), query
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)
        print("MCP OAuth CLI: project pin rejected; missing secret rejected; Slack OAuth reached PKCE authorization without DCR; stopped before consent/token exchange")


if __name__ == "__main__":
    main()
