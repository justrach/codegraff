#!/usr/bin/env python3
"""Test the Runta launcher against an isolated HTTPS model with a private CA.

Run on Linux with Python 3 and openssl. No network beyond loopback is needed.
"""

import argparse
import http.server
import json
import os
from pathlib import Path
import shlex
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading


class Model(http.server.BaseHTTPRequestHandler):
    def parse_request(self):
        self.server.request_count += 1
        return super().parse_request()

    def log_message(self, *_args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append((self.path, body["model"]))
        message = {"role": "assistant", "content": "TLS verified"}
        if body.get("stream"):
            kind = "text/event-stream"
            chunk = {
                "choices": [{"index": 0, "delta": message, "finish_reason": "stop"}]
            }
            response = f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n".encode()
        else:
            kind = "application/json"
            response = json.dumps(
                {"choices": [{"index": 0, "message": message, "finish_reason": "stop"}]}
            ).encode()
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)


def certificates(root):
    def openssl(args):
        subprocess.run(
            ["openssl", *args.split()], cwd=root, check=True, stderr=subprocess.PIPE
        )

    openssl(
        "req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=TestRoot "
        "-addext basicConstraints=critical,CA:TRUE -keyout ca.key -out ca.pem"
    )
    for host in ("localhost", "wrong.invalid"):
        openssl(
            f"req -newkey rsa:2048 -nodes -subj /CN={host} "
            "-keyout leaf.key -out leaf.csr"
        )
        (root / "leaf.ext").write_text(
            f"subjectAltName=DNS:{host}\nbasicConstraints=CA:FALSE\n"
            "extendedKeyUsage=serverAuth\n"
        )
        openssl(
            "x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial "
            "-days 1 -out leaf.pem -extfile leaf.ext"
        )
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(root / "leaf.pem", root / "leaf.key")
        yield context


def trial(binary, root, name, context):
    case = root / name
    work = case / "task"
    work.mkdir(parents=True)
    # A pre-existing state directory disables the launcher's delayed second try.
    (work / ".graff").mkdir()
    (case / "bin").mkdir()
    (case / "bin/graff").symlink_to(binary)
    (case / "prompt").write_text("Reply briefly.")
    launcher = Path(__file__).with_name("run.sh").read_text()
    assert launcher.count("OUT=/tmp/codegraff-arena") == 1
    (case / "run.sh").write_text(
        launcher.replace(
            "OUT=/tmp/codegraff-arena", "OUT=" + shlex.quote(str(case / "logs"))
        )
    )
    with socketserver.TCPServer(("127.0.0.1", 0), Model) as server:
        server.socket = context.wrap_socket(server.socket, server_side=True)
        server.request_count = 0
        server.requests = []
        thread = threading.Thread(
            target=server.serve_forever, args=(0.05,), daemon=True
        )
        thread.start()
        env = dict(
            HOME=str(case),
            PATH=os.pathsep.join((str(Path(sys.executable).parent), os.defpath)),
            GRAFF_FLAKE_RETRY_MS="1",
            RUNTA_MODEL_API_KEY="offline-placeholder",
            RUNTA_MODEL_API_FORMAT="openai_chat_completions",
            RUNTA_MODEL_BASE_URL=f"https://localhost:{server.server_address[1]}/v1",
            RUNTA_ERROR_PATH=str(case / "error"),
        )
        if name != "untrusted":
            env["SSL_CERT_FILE"] = str(root / "ca.pem")
        try:
            result = subprocess.run(
                ["sh", case / "run.sh", case / "prompt", "deepseek-flash", "max"],
                cwd=work,
                env=env,
                capture_output=True,
                text=True,
                timeout=45,
            )
        finally:
            server.shutdown()
            thread.join()
    assert result.returncode == (0 if name == "trusted" else 75), (name, result.stderr)
    steps = json.loads((case / "logs/trajectory.json").read_text())["steps"]
    if name == "trusted":
        assert server.requests == [("/v1/chat/completions", "deepseek-flash")]
        assert steps[-1]["source"] == "agent" and steps[-1]["message"] == "TLS verified"
    else:
        assert server.request_count == 0
        assert [s["source"] for s in steps] == ["user"]
        assert "TLS" in (case / "error").read_text()
    print(
        f"PASS {name}: exit {result.returncode}, {len(server.requests)} model requests"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    binary = parser.parse_args().binary.resolve(strict=True)
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp).resolve()
        valid, wrong = certificates(root)
        trial(binary, root, "trusted", valid)
        trial(binary, root, "untrusted", valid)
        trial(binary, root, "wrong-host", wrong)


if __name__ == "__main__":
    main()
