"""Offline stdio ACP fixture shared by the wire suite and the upstream TCK."""
import hashlib
import json
import os
import selectors
import signal
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "eval"))
from mock_model import ScriptedModel

SCHEMA_PATH = Path(__file__).resolve().parent / "fixtures/acp-v2/schema.json"
SCHEMA_SHA256 = "86dae71cce55d412b927383cb3838ea560bdbf683ea8903bede75785fc79c494"
TEXT = lambda text: {"type": "text", "text": text}


class Schema:
    """Check the emitted shapes exercised here; not a general JSON Schema engine.

    The schema's open unions allow unknown future variants. Do not use their
    catch-all to excuse a malformed *known* discriminator on agent output.
    """

    def __init__(self):
        data = SCHEMA_PATH.read_bytes()
        assert hashlib.sha256(data).hexdigest() == SCHEMA_SHA256, "ACP schema pin changed"
        self.root = json.loads(data)

    def check(self, value, rule, path):
        if isinstance(rule, str):
            rule = self.root["$defs"][rule.removeprefix("#/$defs/")]
        if "$ref" in rule:
            self.check(value, rule["$ref"], path)
        for sub in rule.get("allOf", []):
            self.check(value, sub, path)
        if "anyOf" in rule:
            choices = rule["anyOf"]
            tagged = [sub for sub in choices if isinstance(value, dict) and any(
                "const" in prop and key in value and prop["const"] == value[key]
                for key, prop in sub.get("properties", {}).items())]
            failures = []
            for sub in tagged or choices:
                try:
                    self.check(value, sub, path)
                    break
                except AssertionError as exc:
                    failures.append(str(exc))
            else:
                raise AssertionError(f"{path}: no schema variant matches: {'; '.join(failures[:4])}")
        types = {"object": dict, "array": list, "string": str, "integer": int,
                 "number": (float, int), "boolean": bool, "null": type(None)}
        if "type" in rule:
            names = rule["type"] if isinstance(rule["type"], list) else [rule["type"]]
            assert any(isinstance(value, types[t]) and not (
                t in ("integer", "number") and type(value) is bool) for t in names), (
                f"{path}: expected {names}, got {type(value).__name__}")
        if "const" in rule:
            assert value == rule["const"], f"{path}: expected {rule['const']!r}, got {value!r}"
        if "enum" in rule:
            assert value in rule["enum"], f"{path}: unknown value {value!r}"
        if isinstance(value, str):
            assert rule.get("minLength", 0) <= len(value) <= rule.get("maxLength", len(value)), path
        if type(value) in (int, float):
            assert rule.get("minimum", value) <= value <= rule.get("maximum", value), path
        if isinstance(value, dict):
            for key in rule.get("required", []):
                assert key in value, f"{path}: missing {key}"
            for key, sub in rule.get("properties", {}).items():
                if key in value:
                    self.check(value[key], sub, f"{path}.{key}")
        if isinstance(value, list) and "items" in rule:
            for i, entry in enumerate(value):
                self.check(entry, rule["items"], f"{path}[{i}]")
        if "if" in rule:
            try:
                self.check(value, rule["if"], path)
            except AssertionError:
                pass
            else:
                self.check(value, rule["then"], path)


SCHEMA = Schema()


def agent_command(binary, root, port, gate):
    home = root / "home"
    home.mkdir(exist_ok=True)
    scratch = root / "tmp"
    scratch.mkdir(exist_ok=True)
    mcp = root / "mcp.json"
    mcp.write_text('{"mcpServers":{}}\n')
    env = {"HOME": str(home), "TMPDIR": str(scratch), "PATH": os.defpath,
           "TERM": "dumb", "NO_COLOR": "1", "AI_GATEWAY_API_KEY": "local-fixture",
           "GRAFF_VERCEL_URL": f"http://127.0.0.1:{port}/v1/chat/completions",
           "GRAFF_FLEET": "off", "GRAFF_NO_TELEMETRY": "1", "GRAFF_NO_ADOPT": "1",
           "GRAFF_BEHAVIOR_UPLOAD": "off", "GRAFF_MCP_CONFIG": str(mcp),
           "GRAFF_NO_SMOLIFY": "1", "GRAFF_NO_NATIVE_FOLD": "1",
           "GRAFF_NO_CODEDB_GUARD": "1"}
    if gate:
        env["GRAFF_ACP_V2"] = "1"
    return [str(binary), "acp", "--yolo", "--old", "--model", "vercel"], env


class Model(ScriptedModel):
    """Numbered model replies can be held until the test observes live ACP state."""

    def __init__(self, script=(), hold=()):
        super().__init__(script, exhausted_text="Unexpected fixture request")
        self.entered = {index: threading.Event() for index in hold}
        self.release = {index: threading.Event() for index in hold}
        self.timed_out = []

    def next_reply(self, body):
        with self._lock:
            index = len(self.requests)
            self.requests.append(body)
        if index in self.release:
            self.entered[index].set()
            if not self.release[index].wait(25):
                self.timed_out.append(index)
        return self.script[index] if index < len(self.script) else {"text": self.exhausted_text}

    def stop(self):
        for gate in self.release.values():
            gate.set()
        super().stop()
        assert not self.timed_out, f"model gate timed out: {self.timed_out}"


@contextmanager
def sandbox(model=None):
    with tempfile.TemporaryDirectory(prefix="graff-acp-wire-") as temp:
        root = Path(temp).resolve()
        work = root / "workspace"
        work.mkdir()
        model = model if model is not None else Model()
        port = model.start(0)
        try:
            yield root, work, model, port
        finally:
            model.stop()


class Acp:
    def __init__(self, binary, root, work, port, gate=True):
        argv, env = agent_command(binary, root, port, gate)
        self.work = work
        self.err = tempfile.TemporaryFile()
        try:
            self.proc = subprocess.Popen(argv, cwd=work, env=env, stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE, stderr=self.err, start_new_session=True)
        except BaseException:
            self.err.close()
            raise
        self.poll = selectors.DefaultSelector()
        self.poll.register(self.proc.stdout, selectors.EVENT_READ)
        self.buffer = b""
        self.seen = []
        self.requests = {}
        self.next_id = 0
        self.version = None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        self.poll.close()
        try:
            self.disconnect()
        except subprocess.TimeoutExpired:
            try:
                os.killpg(self.proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            self.proc.wait(timeout=3)
        finally:
            self.proc.stdout.close()
            self.err.close()

    def disconnect(self):
        if not self.proc.stdin.closed:
            self.proc.stdin.close()
        return self.proc.wait(timeout=3)

    def send_raw(self, payload):
        self.proc.stdin.write(payload + b"\n")
        self.proc.stdin.flush()

    def send(self, method, params, *, notification=False, rid=None, validate=True):
        row = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notification:
            self.next_id += 1
            rid = self.next_id if rid is None else rid
            assert rid not in self.requests, rid
            self.requests[rid] = method
            row["id"] = rid
        if validate and (self.version == 2 or method == "initialize" and "info" in params):
            methods = SCHEMA.root["x-methods"]
            shape = methods["agent"].get(method) or methods["protocol"].get(method)
            if shape:
                SCHEMA.check(params, shape["notification" if notification else "request"], method)
        self.send_raw(json.dumps(row).encode())
        return rid

    def validate(self, row):
        assert isinstance(row, dict) and row.get("jsonrpc") == "2.0", f"invalid ACP envelope: {row!r}"
        if row.get("method") == "session/update" and self.version == 2:
            SCHEMA.check(row["params"], "UpdateSessionNotification", "session/update")
        if "result" in row or "error" in row:
            assert "id" in row and ("result" in row) != ("error" in row), row
        if self.version != 2:
            return
        if ("id" in row and row["id"] is not None) or "result" in row:
            SCHEMA.check(row["id"], "RequestId", "message.id")
        if "error" in row:
            SCHEMA.check(row["error"], "Error", "response.error")
        elif "result" in row:
            method = self.requests.get(row["id"])
            shape = SCHEMA.root["x-methods"]["agent"].get(method)
            if shape:
                SCHEMA.check(row["result"], shape["result"], f"{method} result")

    def until(self, predicate, timeout=9):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                try:
                    row = json.loads(line)
                except (ValueError, UnicodeError) as err:
                    # Keep rejecting malformed stdout; identify blank, partial
                    # and non-protocol frames without dumping their content.
                    raise AssertionError(f"invalid ACP frame after {len(self.seen)} frames: "
                                         f"bytes={len(line)} first_byte={line[:1].hex()} "
                                         f"offset={getattr(err, 'pos', getattr(err, 'start', None))}") from err
                self.seen.append(row)
                self.validate(row)
                if predicate(row):
                    return row
            if self.poll.select(max(0, deadline - time.monotonic())):
                chunk = os.read(self.proc.stdout.fileno(), 65536)
                assert chunk, self.diagnostic("ACP exited before the expected frame")
                self.buffer += chunk
        raise AssertionError(self.diagnostic("ACP response/update timed out"))

    def diagnostic(self, reason):
        size = os.fstat(self.err.fileno()).st_size
        tail = os.pread(self.err.fileno(), 1500, max(0, size - 1500)).decode(errors="replace")
        recent = "\n".join(json.dumps(row)[:1000] for row in self.seen[-8:])
        return f"{reason}; recent frames:\n{recent}\nstderr:\n{tail}"

    def response(self, rid, timeout=9, start=0):
        match = lambda row: "method" not in row and "id" in row and row["id"] == rid
        return next((row for row in self.seen[start:] if match(row)), None) or self.until(match, timeout)

    def call(self, method, params, **kwargs):
        return self.response(self.send(method, params, **kwargs))

    def initialize(self, version, expected=None):
        params = {"protocolVersion": version, "info": {"name": "wire-fixture", "version": "1"}}
        reply = self.call("initialize", params, rid="initialize")
        init = result(reply)
        self.version = init["protocolVersion"]
        assert self.version == (expected if expected is not None else version), init
        if self.version == 2:
            SCHEMA.check(init, "InitializeResponse", "initialize result")
        return init

    def setup(self, method="session/new", **params):
        return self.call(method, {"cwd": str(self.work), "mcpServers": [], **params})

    def prompt(self, sid, text, key=None):
        params = {"sessionId": sid, "prompt": [TEXT(text)]}
        if key is not None:
            params["idempotencyKey"] = key
        return self.send("session/prompt", params)

    def wait_update(self, sid, kind, predicate=lambda _: True, start=0):
        def match(row):
            update = session_update(row, sid, kind)
            return update is not None and predicate(update)
        row = next((row for row in self.seen[start:] if match(row)), None) or self.until(match)
        return row["params"]["update"]


def result(row):
    assert "result" in row and "error" not in row, row
    return row["result"]


def error(row, code):
    assert row.get("error", {}).get("code") == code and "result" not in row, row
    return row["error"]


def session_update(row, sid=None, kind=None):
    if row.get("method") == "session/update":
        params = row["params"]
        update = params["update"]
        if (sid is None or params["sessionId"] == sid) and (kind is None or update["sessionUpdate"] == kind):
            return update
    return None


def updates(rows, sid=None, kind=None):
    return [u for row in rows if (u := session_update(row, sid, kind)) is not None]


def idle(acp, sid, start=0):
    return acp.wait_update(sid, "state_update", lambda u: u["state"] == "idle" and u.get("stopReason") is not None, start)
