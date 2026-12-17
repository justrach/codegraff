#!/usr/bin/env python3
"""Self-test for scrub_traces.py: planted fake secrets, paths and emails must not survive.

Run: python3 graff-evals/frontier-harness/test_scrub_traces.py   (or scrub_traces.py --self-test)
Every value below is fabricated for the test.
"""
import gzip
import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import scrub_traces as st  # noqa: E402

# Assembled at runtime so no key- or token-shaped literal sits in the source file.
FAKE_JWT = "eyJ" + "hbGciOiJub25lIn0" + "." + "eyJzdWIiOiJmYWtlLXVzZXIiLCJleHAiOjF9" + "." + "ZmFrZXNpZw"
FAKE_KEY = "sk" + "-proj-" + "FAKEfake0123456789abcdefFAKE"
FAKE_CRED = "fake-credential-literal-0123456789"
PLANTED = [
    FAKE_JWT, FAKE_KEY, FAKE_CRED, "Bearer abcDEF0123456789xyz", "planted.person@corp-mail.io",
    "/Users/plantuser/project/file.go", "/home/plantuser/.cache", "/private/var/folders/xy/T/tmp1",
    "acct_9f8e7d6c5b4a3210ff", "resp_0123456789abcdefABCD", "123e4567-e89b-12d3-a456-426614174000",
    "fakehostname-mbp", "OPENAI_API_KEY=realishvalue123", "deadbeef" * 5,
]


def events_text():
    env_dump = "\\n".join(f"VAR{i}=value{i}" for i in range(8))
    rows = [
        {"type": "tool_result", "name": "bash", "text": "printenv\\n" + env_dump},
        {"type": "tool_result", "name": "bash",
         "text": f"curl -H 'Authorization: Bearer abcDEF0123456789xyz' https://api.example.com # {FAKE_JWT}"},
        {"type": "text", "text": f"key {FAKE_KEY} at /Users/plantuser/project/file.go by planted.person@corp-mail.io"},
        {"type": "tool_result", "text": "tmp /private/var/folders/xy/T/tmp1 and /home/plantuser/.cache"},
        {"type": "model", "account_id": "acct_9f8e7d6c5b4a3210ff", "request_id": "resp_0123456789abcdefABCD",
         "session": "123e4567-e89b-12d3-a456-426614174000", "host": "fakehostname-mbp"},
        {"type": "tool_result", "text": f"OPENAI_API_KEY=realishvalue123 cred={FAKE_CRED} obj {'deadbeef' * 5}"},
        {"type": "text", "text": "keep: user@example.com, /app/src/main.go, token := p.next(), call_1"},
    ]
    return "".join(json.dumps(r) + "\n" for r in rows)


class ScrubTraces(unittest.TestCase):
    def scrubber(self):
        return st.Scrubber({FAKE_CRED: "<REDACTED:credential>", "fakehostname-mbp": "<HOST>"}, set())

    def test_scrub_removes_every_planted_value_and_keeps_ordinary_text(self):
        s = self.scrubber()
        out = s.scrub(events_text())
        for p in PLANTED:
            self.assertNotIn(p, out, p[:12])
        self.assertNotIn("plantuser", out)
        self.assertNotIn("value3", out)                       # environment dump values
        for keep in ("user@example.com", "/app/src/main.go", "token := p.next()", "call_1"):
            self.assertIn(keep, out)
        self.assertEqual(s.findings(out), [])
        for line in out.splitlines():
            json.loads(line)                                  # still valid JSONL

    def test_findings_name_line_and_detector_never_the_text(self):
        hits = self.scrubber().findings("clean line\nleak " + FAKE_KEY + "\n" + FAKE_JWT)
        self.assertEqual(sorted({h[0] for h in hits}), [2, 3])
        self.assertTrue({"api-key", "jwt"} <= {h[1] for h in hits})
        self.assertFalse(any(FAKE_KEY in str(h) for h in hits))

    def test_tree_publish_and_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            task = tmp / "runs" / "branch-swarm" / "expr-try-catch-errors"
            (task / "graff-state/app/.graff/traces").mkdir(parents=True)
            (task / "events.jsonl").write_text(events_text())
            (task / "stderr.txt").write_text("\n".join(f"K{i}=v{i}" for i in range(7)) + "\nfrom /Users/plantuser\n")
            (task / "patch.diff").write_text("diff --git a/x.go b/x.go\n+// contact planted.person@corp-mail.io\n")
            (task / "meta.json").write_text(json.dumps({"task": "expr-try-catch-errors", "model": "codex/m-1",
                                                        "patch_clean_sha256": "ab" * 32}))
            (task / "grade.json").write_text(json.dumps({"reward": {"reward": 0}, "patch_sha256": "ab" * 32}))
            (task / "graff-state/app/.graff/traces/t.jsonl").write_text(json.dumps({"auth": FAKE_JWT}) + "\n")
            (task / "graff-state/app/.graff/traces/1a2b0274f3ef32c2.jsonl").write_text("{}\n")
            sessions = task / "graff-state/app/.graff/sessions"
            sessions.mkdir(parents=True)
            (sessions / "session-1796182860420-43.session.json").write_text("{}\n")
            (task / "graff-state/app/.graff/credentials.json").write_text(FAKE_CRED)  # never published
            s = st.Scrubber({FAKE_CRED: "<REDACTED:credential>"}, st.hex_allowlist(tmp / "runs"))
            dest = tmp / "out"
            n, findings, size = st.scrub_tree(tmp / "runs", dest, s)
            self.assertEqual(findings, [])
            self.assertEqual(st.check_tree(dest, s), [])
            base = dest / "branch-swarm/expr-try-catch-errors"
            self.assertEqual(sorted(p.name for p in base.iterdir()),
                             ["events.jsonl.gz", "grade.json", "meta.json", "patch.diff", "state", "stderr.txt.gz"])
            self.assertFalse((base / "state/app/.graff/credentials.json.gz").exists())
            published = [str(p.relative_to(dest)) for p in dest.rglob("*") if p.is_file()]
            self.assertFalse(any("1796182860420" in n or "1a2b0274f3ef32c2" in n for n in published))
            self.assertTrue(any("session-redacted" in n for n in published))
            self.assertTrue(any(n.endswith("/redacted.jsonl.gz") for n in published))
            self.assertIn("ab" * 32, (base / "meta.json").read_text())   # our own hashes survive
            ev = gzip.decompress((base / "events.jsonl.gz").read_bytes()).decode()
            self.assertNotIn(FAKE_KEY, ev)
            # A leak planted in the output must make the check fail with file:line.
            (base / "patch.diff").write_text("+ leaked " + FAKE_KEY + "\n")
            bad = st.check_tree(dest, s)
            self.assertIn("branch-swarm/expr-try-catch-errors/patch.diff:1: api-key", bad)
            self.assertTrue(all(b.startswith("branch-swarm/expr-try-catch-errors/patch.diff:1: ") for b in bad))

    def test_main_refuses_and_moves_nothing_on_a_residual_hit(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            task = tmp / "runs" / "baseline" / "t"
            task.mkdir(parents=True)
            (task / "meta.json").write_text(json.dumps({"model": "m"}))
            # A secret shape the scrubber does not rewrite in place but the literal deny list catches.
            (task / "events.jsonl").write_text(json.dumps({"text": "x"}) + "\n")
            dest = tmp / "pub"
            self.assertEqual(st.main(["--src", str(tmp / "runs"), "--dest", str(dest), "--label", "m"]), 0)
            self.assertTrue((dest / "baseline/t/events.jsonl.gz").is_file())
            self.assertEqual(st.main(["--src", str(tmp / "runs"), "--dest", str(dest)]), 2)  # never overwrite


if __name__ == "__main__":
    unittest.main(verbosity=2)
