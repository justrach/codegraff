#!/usr/bin/env python3
"""ADR 0386: a parent and its subagents that hit a plan's quota cap together
all finish on the one promoted fallback credential.

A scripted loopback model stands in for a provider that has both a flat-rate
plan sign-in (seated) and a metered key (parked behind it). It answers by
credential: the parent's first plan request spawns three subagents; every
later plan request gets a quota-cap 429; metered requests succeed. The
children's plan requests are held until all three have arrived, so they hit
the cap together.

Asserted: the run ends with the parent's final answer naming all three
children's results; each child sent exactly one plan request and one metered
request (no retry storm); the parent moved too. Offline: fake credentials in a
temporary HOME, no provider calls.

Usage: python3 scripts/test-plan-cap-siblings.py [path/to/graff]
"""
import json, os, subprocess, sys, tempfile, threading, time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts" / "eval"))
from mock_model import ScriptedModel  # noqa: E402

GRAFF = Path(sys.argv[1] if len(sys.argv) > 1 else REPO / "zig-out/bin/graff").resolve()
PLAN, METERED = "plan-mock-token", "metered-mock-key"
CHILDREN = 3
CAP = json.dumps({"error": {"message": "You exceeded your current quota, please check your plan and billing details.",
                            "type": "insufficient_quota", "code": "insufficient_quota"}})


class PlanCapModel(ScriptedModel):
    def __init__(self):
        super().__init__([])
        self.lock = threading.Lock()
        self.arrived = threading.Condition(self.lock)
        self.calls = []  # (who, credential)
        self.waiting = 0
        self.most_waiting = 0

    def catalog(self):
        return [{"id": "test-model"}]

    def reply_for(self, body, headers):
        self.next_reply(body)
        auth = headers.get("authorization", "")
        cred = "plan" if auth.endswith(PLAN) else "metered" if auth.endswith(METERED) else auth
        first = next((m for m in body.get("messages", []) if m.get("role") == "user"), {})
        text = json.dumps(first)
        who = next((f"child{n}" for n in range(CHILDREN) if f"PLANCAP_CHILD_{n}" in text), "parent")
        with self.lock:
            self.calls.append((who, cred))
            parent_plan = sum(1 for w, c in self.calls if w == "parent" and c == "plan")
        if cred == "plan" and who == "parent" and parent_plan == 1:
            return {"tools": [{"tool": "subagent", "arguments": {
                "description": f"child {n}", "prompt": f"PLANCAP_CHILD_{n}: reply with your marker.",
                "isolation": "shared_cwd"}} for n in range(CHILDREN)]}
        if cred == "plan":
            if who != "parent":
                self.hold_children()
            return {"http_status": 429, "raw_error_body": CAP}
        if cred != "metered":
            return {"http_status": 401, "raw_error_body": json.dumps({"error": {"message": "unknown credential"}})}
        if who != "parent":
            return {"text": f"CHILD_{who[-1]}_DONE"}
        outputs = json.dumps([m for m in body.get("messages", []) if m.get("role") == "tool"])
        done = all(f"CHILD_{n}_DONE" in outputs for n in range(CHILDREN))
        return {"text": "PLANCAP_ALL_DONE" if done else "PLANCAP_MISSING_CHILD"}

    def hold_children(self):
        """Answer no child's plan request until all have one in flight (or 10 s)."""
        with self.arrived:
            self.waiting += 1
            self.most_waiting = max(self.most_waiting, self.waiting)
            self.arrived.notify_all()
            deadline = time.monotonic() + 10
            while self.most_waiting < CHILDREN and time.monotonic() < deadline:
                self.arrived.wait(deadline - time.monotonic())
            self.waiting -= 1


def main():
    model = PlanCapModel()
    port = model.start(0)
    try:
        with tempfile.TemporaryDirectory(prefix="graff-plancap-") as tmp:
            home, work = Path(tmp) / "home", Path(tmp) / "work"
            work.mkdir()
            (home / ".harness").mkdir(parents=True)
            (home / ".harness" / "settings.json").write_text(json.dumps({"ai_title": False, "skills": {"codedbpro": False}}))
            creds = home / ".xai" / "credentials"
            creds.mkdir(parents=True, mode=0o700)
            record = creds / "graff-oauth.json"
            record.write_text(json.dumps({"access_token": PLAN, "refresh_token": "", "expires_at": int(time.time()) + 86_400}))
            record.chmod(0o600)
            (Path(tmp) / "mcp.json").write_text('{"mcpServers":{}}')
            env = {k: v for k, v in os.environ.items() if not k.endswith("_API_KEY") and not k.startswith(("GRAFF_", "CODEX_", "HARNESS_"))}
            env.update(HOME=str(home), NO_COLOR="1", GRAFF_FLEET="off", GRAFF_NO_TELEMETRY="1", GRAFF_LEARN_AUTO="off",
                       GRAFF_BEHAVIOR_UPLOAD="off", GRAFF_NO_SMOLIFY="1", GRAFF_MCP_CONFIG=str(Path(tmp) / "mcp.json"),
                       XAI_API_KEY=METERED, GRAFF_XAI_WIRE="chat",
                       GRAFF_XAI_URL=f"http://127.0.0.1:{port}/v1/chat/completions")
            prompt = json.dumps({"type": "user", "text": "PLANCAP_PARENT: run the three children."})
            done = subprocess.run([str(GRAFF), "--json", "--yolo", "--model", "xai/test-model"], cwd=work, env=env,
                                  input=prompt + "\n", capture_output=True, text=True, timeout=120)
    finally:
        model.stop()

    calls = model.calls
    summary = {w: [c for ww, c in calls if ww == w] for w in ["parent"] + [f"child{n}" for n in range(CHILDREN)]}
    report = f"exit={done.returncode} calls={summary} most_children_waiting={model.most_waiting}"
    failures = []
    if done.returncode != 0:
        failures.append("graff exited non-zero")
    if "PLANCAP_ALL_DONE" not in done.stdout:
        failures.append("the parent's final answer did not name every child's result")
    for n in range(CHILDREN):
        if summary[f"child{n}"] != ["plan", "metered"]:
            failures.append(f"child {n} sent {summary[f'child{n}']}, wanted one plan request then one metered request")
    if summary["parent"] != ["plan", "plan", "metered"]:
        failures.append(f"parent sent {summary['parent']}, wanted plan, plan (capped), metered")
    if failures:
        tail = "\n".join(done.stderr.splitlines()[-20:])
        sys.exit("FAIL " + "; ".join(failures) + f"\n{report}\nstderr tail:\n{tail}")
    print(f"PASS parent and {CHILDREN} subagents finished on the promoted credential ({report})")


if __name__ == "__main__":
    main()
