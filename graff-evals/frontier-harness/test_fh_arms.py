#!/usr/bin/env python3
"""Offline checks for the DeepSWE arm comparison: no Docker, no network, no model.

Run: python3 graff-evals/frontier-harness/test_fh_arms.py

fixtures/swarm-turn-events.jsonl is the stdout of one real `graff --json`
`{"type":"swarm","agents":3}` turn from the feat/swarm-followups binary against the
local scripted model in scripts/test-swarm.py (provider/model names replaced by
`mock`, temp paths by /work). Three workers, one over-cap batch refused.
"""
import argparse
import base64
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent))

import fh_arms  # noqa: E402
import compare_arms  # noqa: E402

FIXTURE = HERE / "fixtures" / "swarm-turn-events.jsonl"


def ns(**kw):
    keys = ("arm", "graff_bin", "invoke", "agents", "model", "subagent_model", "append", "cred", "effort",
            "image_source", "platform", "out", "arm_dir")
    return argparse.Namespace(**{k: kw.get(k) for k in keys})


def fake_jwt(exp: float) -> str:
    enc = lambda o: base64.urlsafe_b64encode(json.dumps(o).encode()).decode().rstrip("=")
    return f"{enc({'alg': 'none'})}.{enc({'exp': int(exp)})}.sig"


class StagingPaths(unittest.TestCase):
    def test_defaults_are_the_documented_tmp_paths(self):
        p = fh_arms.staging_paths({})
        self.assertEqual(p.task_pack, "/tmp/frontier-harness-eval")
        self.assertEqual(p.deep_swe, "/tmp/deep-swe")
        self.assertEqual(p.tb_tests, "/tmp/tb-tests/original-tasks")
        self.assertEqual(p.graff_bin, "/tmp/graff-linux-x64")
        self.assertEqual(p.bin_baseline, "/tmp/graff-linux-x64")
        self.assertEqual(p.bin_branch, "/tmp/graff-linux-x64-branch")

    def test_stage_dir_moves_defaults_and_specific_vars_win(self):
        p = fh_arms.staging_paths({"FH_STAGE": "/s", "FH_DEEP_SWE": "/x/deep"})
        self.assertEqual(p.task_pack, "/s/frontier-harness-eval")
        self.assertEqual(p.deep_swe, "/x/deep")
        self.assertEqual(p.bin_baseline, "/s/bin/graff-linux-x64-main")
        self.assertEqual(p.bin_branch, "/s/bin/graff-linux-x64-branch")


class ArmResolution(unittest.TestCase):
    def test_no_arm_keeps_the_original_run_shape(self):
        c = fh_arms.resolve_arm(ns(), {})
        self.assertIsNone(c.arm)
        self.assertEqual((c.invoke, c.append, c.model, c.graff_bin), ("p", "coached", "grok-4.6", "/tmp/graff-linux-x64"))
        self.assertEqual((c.cred, c.image_source), ("auto", "pack"))
        self.assertTrue(c.run_root.endswith("frontier-harness/results.runs"))

    def test_three_arms(self):
        env = {"FH_STAGE": "/s", "FH_CRED": "codex"}
        base = fh_arms.resolve_arm(ns(arm="baseline", subagent_model="gpt-6.2-sol"), env)
        solo = fh_arms.resolve_arm(ns(arm="branch-solo", subagent_model="gpt-6.2-sol"), env)
        swarm = fh_arms.resolve_arm(ns(arm="branch-swarm", subagent_model="gpt-6.2-sol"), env)
        self.assertEqual(base.graff_bin, "/s/bin/graff-linux-x64-main")
        self.assertEqual(solo.graff_bin, swarm.graff_bin)
        self.assertEqual(solo.graff_bin, "/s/bin/graff-linux-x64-branch")
        for c in (base, solo, swarm):
            self.assertEqual(c.invoke, "json")          # same tool surface on every arm
            self.assertEqual(c.append, "none")          # BENCH_APPEND off
            self.assertEqual(c.image_source, "deepswe")  # the board's images, which the pinned tests expect
            self.assertEqual(c.model, "codex/gpt-6.2-astra")
            self.assertEqual(c.subagent_model, "codex/gpt-6.2-sol")
        self.assertEqual((base.swarm, solo.swarm, swarm.swarm), (False, False, True))
        self.assertEqual((base.agents, solo.agents, swarm.agents), (None, None, 6))
        self.assertEqual(swarm.out, "/s/runs/branch-swarm/results.jsonl")
        self.assertEqual(swarm.run_root, "/s/runs/branch-swarm")

    def test_flags_beat_env_and_bad_values_refuse(self):
        c = fh_arms.resolve_arm(ns(arm="branch-swarm", agents=4, model="chatgpt-new/gpt-6.2-astra"),
                                {"FH_SWARM_AGENTS": "8", "FH_CRED": "codex"})
        self.assertEqual(c.agents, 4)
        self.assertEqual(c.model, "chatgpt-new/gpt-6.2-astra")  # an explicit route is kept
        self.assertEqual(fh_arms.resolve_arm(ns(), {"FH_ARM": "branch-solo"}).arm, "branch-solo")
        for bad in (ns(arm="nope"), ns(arm="branch-swarm", invoke="p"), ns(arm="branch-swarm", agents=9),
                    ns(cred="password"), ns(append="maybe")):
            with self.assertRaises(ValueError):
                fh_arms.resolve_arm(bad, {})

    def test_request_lines_and_command(self):
        swarm = fh_arms.resolve_arm(ns(arm="branch-swarm", agents=3, subagent_model="s", effort="high"), {})
        lines = [json.loads(l) for l in fh_arms.json_request_lines(swarm, 'Fix "it"\nnow').splitlines()]
        self.assertEqual(lines, [{"type": "set_effort", "level": "high"},
                                 {"type": "swarm", "text": 'Fix "it"\nnow', "agents": 3}])
        solo = fh_arms.resolve_arm(ns(arm="branch-solo"), {})
        self.assertEqual([json.loads(l) for l in fh_arms.json_request_lines(solo, "x").splitlines()],
                         [{"type": "user", "text": "x"}])
        cmd = fh_arms.shell_command(swarm, has_append=False)
        self.assertEqual(cmd, "exec /usr/local/bin/graff --json --model gpt-6.2-astra --yolo "
                              "--subagent-model s")
        self.assertNotIn("--append-system-prompt", cmd)
        legacy = fh_arms.resolve_arm(ns(), {})
        self.assertIn('-p "$(cat /prompt.md)"', fh_arms.shell_command(legacy, has_append=True))
        self.assertIn('--append-system-prompt "$(cat /append.md)"', fh_arms.shell_command(legacy, has_append=True))

    def test_row_meta_records_the_arm(self):
        c = fh_arms.resolve_arm(ns(arm="branch-swarm", subagent_model="s"), {"FH_CRED": "codex"})
        m = fh_arms.row_meta(c, "graff v1", "coaching")
        self.assertEqual((m["arm"], m["graff_version"], m["agents"], m["bench_append"], m["bench_append_sha256"]),
                         ("branch-swarm", "graff v1", 6, "none", None))
        self.assertEqual(m["subagent_model"], "codex/s")


class EventParsing(unittest.TestCase):
    def test_recorded_swarm_turn(self):
        r = fh_arms.parse_events(FIXTURE.read_text())
        self.assertEqual(r["events"], 32)
        self.assertEqual(r["turns"], 1)
        self.assertEqual(r["calls"], 7)               # process tally: 4 root + 3 worker calls
        self.assertEqual(r["root_model_calls"], 4)
        self.assertEqual(r["root_tool_calls"], 3)     # refused batch, accepted batch, agent_output
        self.assertEqual(r["root_tool_errors"], 1)
        self.assertEqual((r["workers"], r["workers_ok"], r["worker_tool_calls"], r["tool_calls"]), (3, 3, 0, 3))
        self.assertEqual(r["swarm_event"], {"agents": 3, "requested": 3})
        self.assertEqual((r["tok_in"], r["tok_cached"], r["tok_out"]), (56, 0, 28))
        self.assertTrue(r["tok_usage_complete"])
        self.assertEqual(sorted(w["id"] for w in r["agent_usage"])[0], "sa-000-757ba906")

    def test_last_turn_wins_and_noise_is_skipped(self):
        text = "\n".join([
            "not json", '{"type":"tool_call_finished","is_error":false}', '{"broken',
            '{"type":"turn","api_calls":2,"input_tokens":10,"cache_read_tokens":4,"output_tokens":1}',
            '{"type":"agent_usage","id":"sa-1","ok":false,"tool_calls":5}',
            '{"type":"turn","api_calls":5,"input_tokens":30,"cache_read_tokens":9,"output_tokens":3}',
            '{"type":"error","message":"boom"}'])
        r = fh_arms.parse_events(text)
        self.assertEqual((r["turns"], r["calls"], r["tok_in"], r["events_unparsed"]), (2, 5, 30, 1))
        self.assertEqual((r["workers_ok"], r["tool_calls"], r["event_errors"]), (0, 6, ["boom"]))

    def test_no_turn_leaves_usage_unset(self):
        r = fh_arms.parse_events('{"type":"error","message":"x"}\n')
        self.assertNotIn("calls", r)


class Patches(unittest.TestCase):
    def test_strip_scratch_keeps_real_changes(self):
        patch = (b"diff --git a/.graff/sessions/a.json b/.graff/sessions/a.json\nnew file\n+{}\n"
                 b"diff --git a/src/x.py b/src/x.py\n--- a/src/x.py\n+++ b/src/x.py\n@@ -1 +1 @@\n-a\n+b\n"
                 b"diff --git a/.graff/worktrees/w b/.graff/worktrees/w\n+Subproject commit abc\n")
        out = fh_arms.strip_scratch(patch)
        self.assertEqual(out, b"diff --git a/src/x.py b/src/x.py\n--- a/src/x.py\n+++ b/src/x.py\n@@ -1 +1 @@\n-a\n+b\n")
        self.assertEqual(fh_arms.strip_scratch(b""), b"")


class Credentials(unittest.TestCase):
    SECRET_A, SECRET_R = "acc-SECRET-VALUE", "ref-SECRET-VALUE"

    def test_codex_copy_drops_refresh_and_checks_expiry(self):
        now = 1_800_000_000
        tok = fake_jwt(now + 5 * 3600)
        raw = json.dumps({"auth_mode": "chatgpt", "tokens": {"access_token": tok, "refresh_token": self.SECRET_R,
                                                             "id_token": "i", "account_id": "a"}}).encode()
        data, hours = fh_arms.container_credential("codex", raw, now=now, min_hours=3)
        obj = json.loads(data)
        self.assertEqual(obj["tokens"]["refresh_token"], "")
        self.assertEqual(obj["tokens"]["access_token"], tok)
        self.assertAlmostEqual(hours, 5.0)
        with self.assertRaises(fh_arms.CredentialError) as e:
            fh_arms.container_credential("codex", raw, now=now, min_hours=6)
        self.assertNotIn(tok, str(e.exception))
        self.assertNotIn(self.SECRET_R, str(e.exception))

    def test_chatgpt_new_uses_expires_at_and_needs_plan_scope(self):
        now = 1_800_000_000
        rec = {"access_token": self.SECRET_A, "refresh_token": self.SECRET_R, "expires_at": now + 3600,
               "scopes": ["openid", "chatgpt.tokens.use.direct"]}
        data, hours = fh_arms.container_credential("chatgpt-new", json.dumps(rec).encode(), now=now, min_hours=0.5)
        self.assertEqual(json.loads(data)["refresh_token"], "")
        self.assertAlmostEqual(hours, 1.0)
        for bad in (dict(rec, scopes=["openid"]), dict(rec, access_token="")):
            with self.assertRaises(fh_arms.CredentialError) as e:
                fh_arms.container_credential("chatgpt-new", json.dumps(bad).encode(), now=now, min_hours=0.5)
            self.assertNotIn(self.SECRET_R, str(e.exception))
        with self.assertRaises(fh_arms.CredentialError) as e:  # ~1 h sign-in vs a 3 h floor
            fh_arms.container_credential("chatgpt-new", json.dumps(rec).encode(), now=now)
        self.assertNotIn(self.SECRET_A, str(e.exception))
        with self.assertRaises(fh_arms.CredentialError) as e:
            fh_arms.container_credential("codex", b"{not json " + self.SECRET_R.encode(), now=now)
        self.assertNotIn(self.SECRET_R, str(e.exception))

    def test_paths_follow_the_source(self):
        env = {"HOME": "/h"}
        self.assertEqual(fh_arms.credential_spec("codex", env).host_path, "/h/.codex/auth.json")
        self.assertEqual(fh_arms.credential_spec("codex", dict(env, CODEX_HOME="/c")).host_path, "/c/auth.json")
        self.assertEqual(fh_arms.credential_spec("chatgpt-new", env).host_path, "/h/.graff/credentials/chatgpt-new.json")
        self.assertEqual(fh_arms.credential_spec("codex", env).container_path, "/root/.codex/auth.json")


class Comparison(unittest.TestCase):
    def write(self, d, name, rows):
        d.mkdir(parents=True, exist_ok=True)
        (d / name).write_text("".join(json.dumps(r) + "\n" for r in rows))

    def test_table_shows_missing_and_stale_never_infers(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.write(root / "a", "grades.jsonl", [
                {"task": "t1", "reward": {"reward": 1, "f2p": 1.0, "p2p": 1.0, "apply_failed": 0},
                 "f2p": 1.0, "p2p": 1.0, "apply_failed": False, "patch_sha256": "aa"},
                {"task": "t2", "pass_": False, "error": "no reward.json", "patch_sha256": "bb"}])
            self.write(root / "a", "results.jsonl", [
                {"task": "t1", "wall_s": 100.0, "calls": 10, "tool_calls": 20, "tok_in": 1000, "tok_out": 50,
                 "patch_clean_sha256": "aa"},
                {"task": "t2", "wall_s": 50.0, "calls": 5, "patch_clean_sha256": "zz"},
                {"task": "t3", "wall_s": 7.0, "calls": 1, "pass_": True}])   # run row only: no grade
            arms = [compare_arms.load_arm("a", root / "a"), compare_arms.load_arm("b", root / "b")]
            out = compare_arms.table(arms, ["t1", "t2", "t3"])
            lines = {tuple(l.split()[:3]): l for l in out.splitlines() if l.startswith("t")}
            self.assertIn("stale", lines[("t2", "a", "FAIL")])
            self.assertIn(("t3", "a", "missing"), lines)           # pass_ in the run row is ignored
            self.assertIn(("t1", "b", "missing"), lines)
            self.assertIn(("t1", "a", "1"), lines)
            totals = [l.split() for l in out.splitlines()[-2:]]
            self.assertEqual(totals[0][:5], ["a", "1", "2", "1", "3"])     # pass graded missing runs
            self.assertEqual(totals[0][5:7], ["157", "16"])                # wall, calls
            self.assertEqual(totals[1][:5], ["b", "0", "0", "3", "0"])


class Wiring(unittest.TestCase):
    def test_grade_swe_dirs(self):
        import grade_swe
        pd, out, label, src, plat, tasks, j, layout = grade_swe.resolve(["--arm", "branch-solo"], {"FH_STAGE": "/s"})
        self.assertEqual((src, layout), ("deepswe", True))
        self.assertEqual((str(pd), str(out), label), ("/s/runs/branch-solo", "/s/runs/branch-solo/grades.jsonl",
                                                     "branch-solo"))
        self.assertEqual(str(grade_swe.patch_path(pd, "t", layout)), "/s/runs/branch-solo/t/patch.diff")
        pd, out, label, src, *_ = grade_swe.resolve(["kimi-k3"], {})
        self.assertEqual(src, "pack")
        self.assertTrue(str(pd).endswith("patches/kimi-k3") and str(out).endswith("swe-grades-kimi-k3.jsonl"))
        self.assertEqual(grade_swe.reward_fields({"reward": 0, "f2p": 0.5, "apply_failed": 1})["apply_failed"], True)
        self.assertEqual(grade_swe.container_name("branch/swarm x", "t", "run1"), "grade-branch-swarm-x-run1-t")
        self.assertNotEqual(grade_swe.container_name("branch/swarm x", "t", "run1"),
                            grade_swe.container_name("branch/swarm x", "t", "run2"))

    def test_fh_run_dry_run(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith("FH_")}
        env["FH_STAGE"] = "/s"
        p = subprocess.run([sys.executable, str(HERE / "fh_run.py"), "--arm", "branch-swarm", "--agents", "4",
                            "--model", "codex/gpt-6.2-astra", "--subagent-model", "codex/gpt-6.2-sol", "--dry-run"],
                           capture_output=True, text=True, env=env, timeout=60)
        self.assertEqual(p.returncode, 0, p.stderr)
        cfg = json.loads(p.stdout)
        self.assertEqual(cfg["command"], "exec /usr/local/bin/graff --json --model codex/gpt-6.2-astra --yolo "
                                         "--subagent-model codex/gpt-6.2-sol")
        self.assertEqual((cfg["agents"], cfg["append"], cfg["graff_bin"]), (4, "none", "/s/bin/graff-linux-x64-branch"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
