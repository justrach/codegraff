"""The `graff --json` client the arm runner uses: it keeps stdin open and answers questions.

`--json` assumes a client is attached, so graff offers `ask_user` and blocks on stdin
for the reply. Feeding stdin from a file made the question hit EOF and ended the turn
with no work done. This client instead:

* writes the request line(s) and keeps stdin open;
* streams stdout to the events file line by line, flushing as it goes;
* answers every `ask_user` event with the fixed CANNED_ANSWER, using the protocol's
  answer line (tools.parseAnswerRequest):
      {"type":"answer","text":"<CANNED_ANSWER>","cancelled":false,"call_id":"<the event's call_id>"}
  and writes a `{"type":"fh_client_answer",...}` record into the events file right after
  the question, so a reader sees both;
* answers a plain-text gate prompt (a tool/plan/template approval line ending in "› ",
  which --yolo should never produce) with "l" (run locally) or "n" (decline);
* closes stdin only when the run is over: once as many `turn` events as turn requests
  have arrived and the stream has then been quiet for `settle_s`. In --json the root
  turn does not end while background work it started is live (run_idle.zig holds it
  until every worker reports, or after 3 silent heartbeats), and nothing starts a new
  turn without client input (mainloop.zig: JSON has no idle wake and no steer queue),
  so the final `turn` event is the end; the settle window still waits for any later
  `turn`, and a later one restarts it.

Nothing here knows about Docker: `argv` is whatever starts graff (a local binary in the
tests, `docker exec -i … graff --json …` in fh_run.py).
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import threading
import time
from pathlib import Path

CANNED_ANSWER = ("No one is available to answer. Use your best judgement, choose the most reasonable "
                 "option yourself, and continue until the task is complete.")
TURN_TYPES = ("user", "review", "swarm")
GATE_PROMPT = re.compile(r"›\s*$")      # "› " at the end of an unterminated stdout line
STARTED = re.compile(r"\[agent (\d+) started")


def answer_line(call_id: str) -> str:
    return json.dumps({"type": "answer", "text": CANNED_ANSWER, "cancelled": False, "call_id": call_id})


def count_turn_requests(request_text: str) -> int:
    n = 0
    for line in request_text.splitlines():
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict) and obj.get("type") in TURN_TYPES and str(obj.get("text") or "").strip():
            n += 1
    return n


class JsonClient:
    def __init__(self, argv, request_text: str, events_path, stderr_path, timeout_s: float,
                 settle_s: float = 5.0, exit_grace_s: float = 120.0, gate_idle_s: float = 3.0,
                 env=None, cwd=None, on_timeout=None):
        self.argv, self.request_text = list(argv), request_text
        self.events_path, self.stderr_path = Path(events_path), Path(stderr_path)
        self.timeout_s, self.settle_s, self.exit_grace_s, self.gate_idle_s = timeout_s, settle_s, exit_grace_s, gate_idle_s
        self.env, self.cwd, self.on_timeout = env, cwd, on_timeout
        self.expected_turns = max(1, count_turn_requests(request_text))
        self.lock = threading.Lock()
        self.wlock = threading.Lock()   # events-file writes come from the reader and the main loop
        self.turns = 0
        self.questions: list[dict] = []
        self.gate_prompts: list[dict] = []
        self.workers_started: set[str] = set()
        self.workers_reported = 0
        self.last_output = time.time()
        self.last_turn_at: float | None = None
        self.partial = b""
        self.stdin_closed_after: str | None = None

    # -- writing ---------------------------------------------------------------
    def _send(self, line: str) -> bool:
        try:
            self.proc.stdin.write(line.encode() + b"\n")
            self.proc.stdin.flush()
            return True
        except (BrokenPipeError, ValueError, OSError):
            return False

    def _record(self, obj: dict) -> None:
        with self.wlock:
            self.events.write(json.dumps(obj).encode() + b"\n")
            self.events.flush()

    # -- reading ---------------------------------------------------------------
    def _handle(self, raw: bytes) -> None:
        with self.wlock:
            self.events.write(raw + b"\n")
            self.events.flush()
        try:
            ev = json.loads(raw)
        except (json.JSONDecodeError, UnicodeDecodeError):
            return
        if not isinstance(ev, dict):
            return
        t = ev.get("type")
        if t == "ask_user":
            call_id = str(ev.get("call_id") or "")
            ok = self._send(answer_line(call_id))
            q = {"call_id": call_id, "question": str(ev.get("question") or "")[:2000], "answered": ok}
            with self.lock:
                self.questions.append(q)
            self._record({"type": "fh_client_answer", "call_id": call_id, "question": q["question"],
                          "text": CANNED_ANSWER, "sent": ok})
        elif t == "turn":
            with self.lock:
                self.turns += 1
                self.last_turn_at = time.time()
        elif t == "agent_usage":
            with self.lock:
                self.workers_reported += 1
        elif t == "tool_result" and isinstance(ev.get("text"), str):
            with self.lock:
                self.workers_started.update(STARTED.findall(ev["text"]))

    def _reader(self) -> None:
        fd = self.proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            with self.lock:
                self.last_output = time.time()
            buf = self.partial + chunk
            *lines, rest = buf.split(b"\n")
            self.partial = rest
            for line in lines:
                self._handle(line)
        if self.partial:
            with self.wlock:
                self.events.write(self.partial + b"\n")
                self.events.flush()
            self.partial = b""

    def _maybe_answer_gate(self) -> None:
        tail = self.partial
        if not tail or time.time() - self.last_output < self.gate_idle_s:
            return
        text = tail.decode("utf-8", "replace")
        if not GATE_PROMPT.search(text):
            return
        reply = "l" if "[l] run locally" in text else "n"
        if self._send(reply):
            self.gate_prompts.append({"prompt": text[-300:], "reply": reply})
            self._record({"type": "fh_client_gate_reply", "prompt": text[-300:], "reply": reply})
            with self.lock:
                self.last_output = time.time()

    # -- run -------------------------------------------------------------------
    def run(self) -> dict:
        self.events_path.parent.mkdir(parents=True, exist_ok=True)
        start = time.time()
        timed_out = False
        with open(self.events_path, "wb") as self.events, open(self.stderr_path, "wb") as err:
            self.proc = subprocess.Popen(self.argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err,
                                         env=self.env, cwd=self.cwd, bufsize=0)
            # Drain stdout before and during the write. A child that answers
            # the first line with more than a pipe buffer, while this thread
            # is still writing the rest, blocks both sides before the timeout
            # loop starts.
            reader = threading.Thread(target=self._reader, daemon=True)
            reader.start()
            writer = threading.Thread(target=self._send, args=(self.request_text.rstrip("\n"),), daemon=True)
            writer.start()
            while True:
                if self.proc.poll() is not None:
                    self.stdin_closed_after = self.stdin_closed_after or "process-exit"
                    break
                now = time.time()
                if now - start > self.timeout_s:
                    timed_out = True
                    self.stdin_closed_after = "timeout"
                    break
                with self.lock:
                    done = (self.turns >= self.expected_turns and self.last_turn_at is not None
                            and now - max(self.last_output, self.last_turn_at) >= self.settle_s)
                if done:
                    self.stdin_closed_after = "final-turn"
                    break
                self._maybe_answer_gate()
                time.sleep(0.05)
            if timed_out and self.on_timeout:
                self.on_timeout()
            self._record({"type": "fh_client_stdin_closed", "after": self.stdin_closed_after,
                          "turns_seen": self.turns, "elapsed_s": round(time.time() - start, 1)})
            try:
                self.proc.stdin.close()
            except OSError:
                pass
            try:
                code = self.proc.wait(timeout=5 if timed_out else self.exit_grace_s)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                code = self.proc.wait(timeout=60)
            reader.join(timeout=30)
            writer.join(timeout=5)
            try:
                self.proc.stdout.close()
            except OSError:
                pass
        return {
            "agent_exit": code,
            "timed_out": timed_out,
            "client_end": self.stdin_closed_after,
            "turns_seen": self.turns,
            "turn_requests": self.expected_turns,
            "questions_auto_answered": len(self.questions),
            "questions": self.questions,
            "auto_answer_text": CANNED_ANSWER,
            "gate_prompts_answered": len(self.gate_prompts),
            "gate_prompts": self.gate_prompts,
            "workers_started": len(self.workers_started),
            "workers_unreported": max(0, len(self.workers_started) - self.workers_reported),
        }


def drive(argv, request_text, events_path, stderr_path, timeout_s, **kw) -> dict:
    return JsonClient(argv, request_text, events_path, stderr_path, timeout_s, **kw).run()
