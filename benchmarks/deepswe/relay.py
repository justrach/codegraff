"""Bridge a networkless benchmark container to one Responses model over docker exec.

The local signed-in Graff account is used only on the host, only on the official
Responses endpoint. No account credentials are mounted or logged by the agents.
"""

import json
import os
import math
from pathlib import Path
import re
import subprocess
import threading
import time

import requests

MODEL = os.getenv("SWE_MODEL", "")
LOGIN = os.getenv("SWE_LOGIN", "")
RATES = os.getenv("SWE_RATES", "")


def rates():
    if not MODEL or not re.fullmatch("[a-z0-9_-]+", LOGIN):
        raise ValueError("Set SWE_MODEL and SWE_LOGIN")
    prices = tuple(map(float, RATES.split(",")))
    if len(prices) != 6 or not all(math.isfinite(x) and x > 0 for x in prices):
        raise ValueError("SWE_RATES needs six positive USD/M rates")
    return prices


EFFORT = "medium"
BASE = "http://127.0.0.1:39071/v1"
FIRE = {"fgrep", "ffd", "fjq", "fdu", "fawk"}
# The only HTTP listener is loopback INSIDE each --network none container.
RELAY = r"""
from http.server import BaseHTTPRequestHandler, HTTPServer
import json,sys
class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def do_GET(self):
        if self.path.split('?')[0] != '/v1/models': return self.send_error(404)
        self.send_response(200); self.send_header('Content-Type','application/json'); self.end_headers()
        self.wfile.write(json.dumps({'object':'list','data':[{'id':sys.argv[1],'object':'model'}]}).encode())
    def do_POST(self):
        if self.path != '/v1/responses':
            print('unsupported route',self.path.partition('?')[0][:60],file=sys.stderr)
            return self.send_error(404)
        n=int(self.headers.get('Content-Length', '0'))
        if not 0 < n < 16*1024*1024: return self.send_error(413)
        print(json.dumps(json.loads(self.rfile.read(n)),separators=(',',':')),flush=True)
        status=int(sys.stdin.buffer.readline())
        self.send_response(status)
        self.send_header('Content-Type','text/event-stream' if status==200 else 'application/json')
        self.send_header('Connection','close'); self.end_headers()
        connected=True
        while True:
            chunk=sys.stdin.buffer.readline()
            if not chunk or chunk==b'.\n': break
            if connected:
                try: self.wfile.write(chunk)
                except OSError: connected=False
server=HTTPServer(('127.0.0.1',39071),Handler)
print('READY',flush=True)
server.serve_forever()
"""


def normalized(req):
    # The plan accepts stateless, streamed Responses, not the full API-key surface.
    if req["model"] != MODEL or "previous_response_id" in req:
        raise ValueError("wrong model or stateful request")
    for key in (
        "temperature",
        "top_p",
        "max_output_tokens",
        "metadata",
        "truncation",
        "prompt_cache_retention",
        "user",
        "safety_identifier",
        "service_tier",
        "top_logprobs",
    ):
        req.pop(key, None)
    if not isinstance(req.get("input"), list):
        raise ValueError("expected Responses input items")
    for item in req["input"]:
        if item.get("role") == "system":
            item["role"] = "developer"
    req.update(store=False, stream=True)
    req["reasoning"] = dict(req.get("reasoning") or {}, effort=EFFORT)
    return req


def usage_row(response):
    if not response["model"].startswith(MODEL) or response["status"] != "completed":
        raise ValueError("unexpected response model or status")
    u = response["usage"]
    i, o, c = (
        u["input_tokens"],
        u["output_tokens"],
        u["input_tokens_details"]["cached_tokens"],
    )
    if not (0 <= c <= i and 0 < o and i + o == u["total_tokens"]):
        raise ValueError("incomplete usage")
    # USD per million, not subscription charges.
    fresh, cached, out = rates()[3:] if i > 272000 else rates()[:3]
    usd = ((i - c) * fresh + c * cached + o * out) / 1e6
    tools, commands = [], []
    for item in response["output"]:
        if item["type"] not in ("function_call", "custom_tool_call"):
            continue
        name = item["name"]
        tools.append(name)
        if name in ("bash", "shell", "rlm", "codemode"):
            commands += re.findall(
                r"\b(?:ffd|fgrep|fdu|fjq|fawk)\b", item.get("arguments", "")
            )
    return dict(
        input=i,
        cached=c,
        output=o,
        total=i + o,
        reasoning=u["output_tokens_details"]["reasoning_tokens"],
        list_usd=round(usd, 7),
        tools=tools,
        fire_mentions=commands,
        model=response["model"],
    )


class Link:
    def __init__(self, container, dest, probe):
        self.dest, self.probe = dest, probe
        self.rows, self.errors = [], []
        self.requests = 0
        self.proc = subprocess.Popen(
            ["docker", "exec", "-i", container, "python3", "-u", "-c", RELAY, MODEL],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        if self.proc.stdout.readline().strip() != b"READY":
            raise RuntimeError("relay not ready")
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        with requests.Session() as session:
            session.trust_env = False
            for raw in self.proc.stdout:
                self.requests += 1
                if (
                    self.requests > (2 if self.probe else 65)
                    or sum(r["output"] for r in self.rows) >= 35000
                ):
                    self.errors.append("request budget")
                    self.reject("budget")
                    continue
                try:
                    req = normalized(json.loads(raw))
                    self.forward(session, req)
                except Exception as e:
                    self.errors.append(type(e).__name__)
                    print(self.dest.name, "transport:", type(e).__name__, flush=True)
                    try:
                        self.reject("transport")
                    except BrokenPipeError:
                        break

    def reject(self, reason):
        msg = json.dumps(
            {"error": {"message": reason, "type": "invalid_request_error"}}
        ).encode()
        self.proc.stdin.write(b"400\n" + msg + b"\n.\n")
        self.proc.stdin.flush()

    def forward(self, session, req):
        account = json.loads(
            (Path.home() / ".graff/credentials" / (LOGIN + ".json")).read_text()
        )
        if (
            time.time() >= account["expires_at"]
            or "chatgpt.tokens.use.direct" not in account["scopes"]
        ):
            raise ValueError("plan login unavailable")
        auth = {
            "Authorization": "Bearer " + account["access_token"],
            "Accept": "text/event-stream",
        }
        began = time.monotonic()
        with session.post(
            "https://api.openai.com/v1/responses",
            headers=auth,
            json=req,
            stream=True,
            allow_redirects=False,
            timeout=(12, 180),
        ) as res:
            if res.status_code != 200:
                info = res.json()
                err = info.get("error") or info.get("detail") or {}
                code = (
                    (err.get("code") or err.get("error_code") or err.get("param"))
                    if isinstance(err, dict)
                    else None
                )
                reason = f"HTTP {res.status_code}: {str(code)[:80]}"
                self.errors.append(reason)
                print(self.dest.name, reason, flush=True)
                return self.reject(reason)
            self.proc.stdin.write(b"200\n")
            self.proc.stdin.flush()
            completed = False
            for line in res.iter_lines(chunk_size=1024):
                if line.startswith(b"data: {"):
                    ev = json.loads(line[6:])
                    if ev.get("type") == "response.completed":
                        record = usage_row(ev["response"])
                        record.update(
                            seconds=round(time.monotonic() - began, 3),
                            fire_hint="For unindexed searches, call Fire directly"
                            in str(req.get("instructions", ""))
                            or any(
                                "For unindexed searches, call Fire directly"
                                in str(v.get("content", ""))
                                for v in req["input"]
                                if v.get("role") == "developer"
                            ),
                            advertised_fire=sorted(
                                {x.get("name") for x in req.get("tools", [])} & FIRE
                            ),
                        )
                        self.rows.append(record)
                        with (self.dest / "usage.jsonl").open("a") as f:
                            print(json.dumps(record), file=f)
                        completed = True
                    elif ev.get("type") in (
                        "response.failed",
                        "error",
                        "response.incomplete",
                    ):
                        err = (
                            (ev.get("response") or {}).get("error")
                            or ev.get("error")
                            or ev
                        )
                        code = err.get("code") if isinstance(err, dict) else None
                        reason = ev["type"]
                        if isinstance(code, str) and re.fullmatch(
                            r"[a-z_]{1,64}", code
                        ):
                            reason += ":" + code
                        self.errors.append(reason)
                        print(self.dest.name, reason, flush=True)
                self.proc.stdin.write(line + b"\n")
                if not line:
                    self.proc.stdin.flush()
            if not completed:
                self.errors.append("usage missing")
            self.proc.stdin.write(b".\n")
            self.proc.stdin.flush()

    def close(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        self.thread.join(5)
