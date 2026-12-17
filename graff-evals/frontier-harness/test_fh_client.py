#!/usr/bin/env python3
"""The arm runner's --json client against a real graff binary and the local scripted model.

Run: GRAFF_BIN=<native graff> python3 graff-evals/frontier-harness/test_fh_client.py
Offline: the model is scripts/eval/mock_model.py on 127.0.0.1; no Docker, no network.
Skips when GRAFF_BIN is unset or missing. The swarm case needs a binary that accepts
{"type":"swarm"} (feat/swarm-followups or later).

Checks:
* an ask_user question gets the canned answer and the same turn continues to its end;
* a file-fed stdin (the old runner) is what ended the turn early: graff reports
  "user ended input without answering";
* a swarm turn whose root parks on background workers ends only after they report,
  the client closes stdin after that final turn, and graff exits 0;
* in every client run the stdin-closed record comes after the turn event.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(REPO / "scripts" / "eval"))
import fh_client  # noqa: E402
from mock_model import ScriptedModel  # noqa: E402

GRAFF = os.environ.get("GRAFF_BIN", "")
TIMEOUT = 120
LOCAL_NETWORK_ENV = {k: "" for k in ("http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY")}
LOCAL_NETWORK_ENV.update(no_proxy="*", NO_PROXY="*")


def env_for(home: Path, port: int) -> dict:
    env = {k: v for k, v in os.environ.items()
           if not k.endswith("_API_KEY") and not k.startswith(("GRAFF_", "HARNESS_"))}
    env.update(HOME=str(home), AI_GATEWAY_API_KEY="local", GRAFF_FLEET="off",
               GRAFF_VERCEL_URL=f"http://127.0.0.1:{port}/v1/chat/completions",
               GRAFF_NO_TELEMETRY="1", GRAFF_BEHAVIOR_UPLOAD="off", GRAFF_NO_SMOLIFY="1", NO_COLOR="1",
               GRAFF_HEARTBEAT_SECS="0")
    env.update(LOCAL_NETWORK_ENV)
    return env


def argv():
    return [GRAFF, "--json", "--yolo", "--old", "--no-lean", "--model", "vercel"]


def latest_user(body):
    return json.dumps(next((m for m in reversed(body.get("messages", [])) if m.get("role") == "user"), {}).get("content", ""))


def last_tool(body):
    return json.dumps(next((m for m in reversed(body.get("messages", [])) if m.get("role") == "tool"), {}))


def events(path: Path):
    out = []
    for line in path.read_text().splitlines():
        try:
            out.append(json.loads(line))
        except json.JSONDecodeError:
            pass
    return out


class AskModel(ScriptedModel):
    """Root asks one question, then finishes once it has the answer."""

    def __init__(self):
        super().__init__([])
        self.lock = threading.Lock()
        self.saw_answer = None
        self.root_calls = 0

    def next_reply(self, body):
        super().next_reply(body)
        if not body.get("tools") or "ASK_TASK" not in latest_user(body):
            return {"text": "Ask fixture"}  # title / recap side requests
        with self.lock:
            self.root_calls += 1
            step = self.root_calls
        if step == 1:
            return {"tool": "ask_user", "arguments": {"question": "There is no main branch. Which base should I use?"}}
        with self.lock:
            self.saw_answer = last_tool(body)
        return {"text": "ASK_DONE after the answer"}


class ParkModel(ScriptedModel):
    """Root launches two background workers and ends its reply; the held turn wakes it
    when they report, and only then does it finish."""

    def __init__(self):
        super().__init__([])
        self.lock = threading.Lock()
        self.root_calls = 0
        self.children = []

    def next_reply(self, body):
        super().next_reply(body)
        user = latest_user(body)
        marks = re.findall(r"PARK_TASK:(ROOT|ONE|TWO)", user)
        if not body.get("tools") or not (marks or "[agent " in user or self.root_calls):
            return {"text": "Park fixture"}
        if marks and marks[-1] != "ROOT":
            with self.lock:
                self.children.append(marks[-1])
            time.sleep(2.0)  # the root parks before either worker reports
            return {"text": "PARK_REPORT_" + marks[-1]}
        with self.lock:
            self.root_calls += 1
            step = self.root_calls
        if step == 1:
            tasks = [{"description": "Note " + n, "prompt": f"PARK_TASK:{n} Report one line; edit nothing."}
                     for n in ("ONE", "TWO")]
            return {"tool": "subagent", "arguments": {"tasks": tasks, "isolation": "shared_cwd",
                                                      "run_in_background": True}}
        if step == 2:
            return {"text": "PARKED waiting for the workers"}
        return {"text": "SWARM_DONE " + ("with reports" if "PARK_REPORT" in json.dumps(body) else "without reports")}


@unittest.skipUnless(GRAFF and Path(GRAFF).is_file(), "set GRAFF_BIN to a native graff binary")
class JsonClientLive(unittest.TestCase):
    def run_client(self, model, request):
        tmp = Path(tempfile.mkdtemp(prefix="fh-client-"))
        home = tmp / "home"
        home.mkdir()
        port = model.start(0)
        try:
            res = fh_client.drive(argv(), request, tmp / "events.jsonl", tmp / "stderr.txt", TIMEOUT,
                                  settle_s=1.0, exit_grace_s=30, env=env_for(home, port), cwd=str(tmp))
        finally:
            model.stop()
        return res, events(tmp / "events.jsonl"), tmp

    def assert_closed_after_turn(self, evs):
        kinds = [e.get("type") for e in evs]
        self.assertIn("turn", kinds)
        self.assertIn("fh_client_stdin_closed", kinds)
        self.assertLess(max(i for i, k in enumerate(kinds) if k == "turn"), kinds.index("fh_client_stdin_closed"))

    def test_ask_user_gets_the_canned_answer_and_the_turn_continues(self):
        model = AskModel()
        res, evs, _ = self.run_client(model, json.dumps({"type": "user", "text": "ASK_TASK do the work"}) + "\n")
        self.assertEqual((res["questions_auto_answered"], res["client_end"], res["turns_seen"], res["agent_exit"]),
                         (1, "final-turn", 1, 0))
        self.assertIn(fh_client.CANNED_ANSWER, model.saw_answer)        # the model got the canned reply
        ask = next(e for e in evs if e.get("type") == "ask_user")
        rec = next(e for e in evs if e.get("type") == "fh_client_answer")
        self.assertEqual((rec["call_id"], rec["text"], rec["sent"]), (ask["call_id"], fh_client.CANNED_ANSWER, True))
        self.assertIn("Which base", rec["question"])
        self.assertIn("ASK_DONE", next(e for e in evs if e.get("type") == "turn")["text"])
        self.assert_closed_after_turn(evs)

    def test_file_fed_stdin_is_what_ended_the_turn_before(self):
        model = AskModel()
        tmp = Path(tempfile.mkdtemp(prefix="fh-client-eof-"))
        (tmp / "home").mkdir()
        port = model.start(0)
        try:
            p = subprocess.run(argv(), input=json.dumps({"type": "user", "text": "ASK_TASK do the work"}) + "\n",
                               capture_output=True, text=True, timeout=TIMEOUT, env=env_for(tmp / "home", port), cwd=tmp)
        finally:
            model.stop()
        self.assertIn("user ended input without answering", model.saw_answer or "")
        self.assertNotIn(fh_client.CANNED_ANSWER, p.stdout)

    def test_swarm_root_parks_then_ends_after_workers_and_exits_cleanly(self):
        model = ParkModel()
        request = json.dumps({"type": "swarm", "text": "PARK_TASK:ROOT two notes", "agents": 2}) + "\n"
        res, evs, tmp = self.run_client(model, request)
        if any("unknown request type" in str(e.get("message", "")) for e in evs if e.get("type") == "error"):
            self.skipTest("binary has no swarm request type")
        self.assertEqual((res["client_end"], res["turns_seen"], res["agent_exit"]), ("final-turn", 1, 0),
                         (tmp / "stderr.txt").read_text()[-2000:])
        self.assertEqual((res["workers_started"], res["workers_unreported"]), (2, 0))
        self.assertEqual(sorted(model.children), ["ONE", "TWO"])
        self.assertGreaterEqual(model.root_calls, 3)                     # woken after parking, then finished
        turn = [e for e in evs if e.get("type") == "turn"][-1]
        self.assertIn("SWARM_DONE with reports", turn["text"])
        self.assertEqual(sum(1 for e in evs if e.get("type") == "agent_usage"), 2)
        self.assert_closed_after_turn(evs)


class JsonClientOffline(unittest.TestCase):
    def test_answer_line_shape_and_turn_request_count(self):
        self.assertEqual(json.loads(fh_client.answer_line("call_7")),
                         {"type": "answer", "text": fh_client.CANNED_ANSWER, "cancelled": False, "call_id": "call_7"})
        req = "\n".join([json.dumps({"type": "set_effort", "level": "high"}),
                         json.dumps({"type": "swarm", "text": "goal", "agents": 3})])
        self.assertEqual(fh_client.count_turn_requests(req), 1)

    def test_scripted_stream_is_answered_and_closed_after_the_turn(self):
        # A stand-in process: asks, waits for one stdin line, echoes it inside the turn, then
        # waits for EOF before exiting (as graff's request loop does).
        script = (
            "import json,sys\n"
            "req=json.loads(sys.stdin.readline()); assert req['type']=='user'\n"
            "print(json.dumps({'type':'ask_user','call_id':'c1','question':'Q?'}),flush=True)\n"
            "ans=json.loads(sys.stdin.readline())\n"
            "print(json.dumps({'type':'turn','text':'got '+ans['text'][:9]+' '+ans['call_id']}),flush=True)\n"
            "rest=sys.stdin.read()\n"
            "sys.exit(0 if rest=='' else 3)\n")
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            res = fh_client.drive([sys.executable, "-c", script], json.dumps({"type": "user", "text": "go"}) + "\n",
                                  tmp / "e.jsonl", tmp / "err.txt", 30, settle_s=0.3)
            evs = events(tmp / "e.jsonl")
        self.assertEqual((res["agent_exit"], res["client_end"], res["questions_auto_answered"]), (0, "final-turn", 1))
        self.assertEqual([e["type"] for e in evs], ["ask_user", "fh_client_answer", "turn", "fh_client_stdin_closed"])
        self.assertEqual(evs[2]["text"], "got No one is c1")

    def test_backpressure_on_both_pipes_still_times_out(self):
        # More than a pipe buffer on both sides. Writing the whole request
        # before reading stdout deadlocks and never reaches the timeout.
        script = "import sys\nsys.stdout.buffer.write(b'x' * 200000)\nsys.stdout.buffer.flush()\nsys.stdin.read()\n"
        request = '{"type":"user","text":"' + ("y" * 200000) + '"}\n'
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            res = fh_client.drive([sys.executable, "-c", script], request, tmp / "e.jsonl", tmp / "err.txt", 2.0)
        self.assertEqual(res["client_end"], "timeout")
        self.assertTrue(res["timed_out"])

    def test_timeout_calls_the_stop_hook(self):
        hit = []
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            res = fh_client.drive([sys.executable, "-c", "import time; time.sleep(30)"], '{"type":"user","text":"x"}\n',
                                  tmp / "e.jsonl", tmp / "err.txt", 1.0, on_timeout=lambda: hit.append(1))
        self.assertTrue(res["timed_out"])
        self.assertEqual((res["client_end"], hit), ("timeout", [1]))


if __name__ == "__main__":
    unittest.main(verbosity=2)
