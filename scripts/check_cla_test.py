#!/usr/bin/env python3
"""Unit tests for scripts/check-cla.py (pure rules + mocked GitHub API flows)."""

from __future__ import annotations

import base64
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("check-cla.py")
SPEC = importlib.util.spec_from_file_location("check_cla", SCRIPT)
assert SPEC and SPEC.loader
cla = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cla)
import cla_rules as rules  # noqa: E402  (check-cla.py put scripts/ on sys.path)


class FakeGitHubClient(cla.GitHubClient):
    """In-memory mock of GitHubClient for deterministic end-to-end tests."""

    def __init__(self, repo: str = "justrach/codegraff", *, has_branch: bool = True):
        super().__init__(repo, token="synthetic-token")
        self.branch_exists = has_branch
        self.ledger_raw: str | None = (
            json.dumps(cla.empty_ledger(), indent=2) + "\n" if has_branch else None
        )
        self.blob_sha = "blob-1" if has_branch else None
        self.pulls: dict[int, dict] = {}
        self.comments: dict[int, list[dict]] = {}
        self.statuses: list[tuple[str, dict]] = []
        self.next_comment_id = 100
        self.fail_first_put_409 = False
        self.comment_write_error: int | None = None
        self.commits: dict[int, list[dict]] = {}

    def request(
        self,
        method: str,
        path: str,
        payload: dict | None = None,
        *,
        allow_404: bool = False,
    ):
        if method == "GET" and "/pulls/" in path and "/commits" in path:
            num = int(path.split("/pulls/")[1].split("/")[0])
            return 200, list(self.commits.get(num, [])), {}

        if method in ("POST", "PATCH") and "/comments" in path and self.comment_write_error:
            raise cla.GitHubAPIError(
                f"GitHub API {method} {path} failed ({self.comment_write_error}): "
                '{"message":"Resource not accessible by integration"}',
                self.comment_write_error,
            )

        if method == "GET" and "/pulls/" in path:
            num = int(path.rsplit("/", 1)[-1])
            return 200, self.pulls[num], {}

        if method == "GET" and "/issues/" in path and "/comments" in path:
            num = int(path.split("/issues/")[1].split("/")[0])
            return 200, list(self.comments.get(num, [])), {}

        if method == "POST" and "/issues/" in path and path.endswith("/comments"):
            num = int(path.split("/issues/")[1].split("/")[0])
            self.next_comment_id += 1
            entry = {
                "id": self.next_comment_id,
                "body": payload["body"],
                "user": {"login": "github-actions[bot]", "type": "Bot"},
            }
            self.comments.setdefault(num, []).append(entry)
            return 201, entry, {}

        if method == "PATCH" and "/issues/comments/" in path:
            cid = int(path.rsplit("/", 1)[-1])
            for items in self.comments.values():
                for item in items:
                    if item["id"] == cid:
                        item["body"] = payload["body"]
                        return 200, item, {}
            raise AssertionError(f"comment {cid} not found")

        if method == "POST" and "/statuses/" in path:
            sha = path.rsplit("/", 1)[-1]
            self.statuses.append((sha, dict(payload or {})))
            return 201, payload, {}

        if method == "GET" and f"/contents/{cla.LEDGER_FILE}" in path:
            if not self.branch_exists or self.ledger_raw is None:
                if allow_404:
                    return 404, None, {}
                raise RuntimeError("404")
            return (
                200,
                {
                    "sha": self.blob_sha,
                    "content": base64.b64encode(self.ledger_raw.encode("utf-8")).decode("ascii"),
                },
                {},
            )

        if method == "GET" and f"/git/ref/heads/{cla.LEDGER_BRANCH}" in path:
            if not self.branch_exists:
                return 404, None, {}
            return 200, {"ref": f"refs/heads/{cla.LEDGER_BRANCH}"}, {}

        if method == "POST" and path.endswith("/git/blobs"):
            self._pending_blob = payload["content"]
            return 201, {"sha": "new-blob-sha"}, {}

        if method == "POST" and path.endswith("/git/trees"):
            return 201, {"sha": "new-tree-sha"}, {}

        if method == "POST" and path.endswith("/git/commits"):
            return 201, {"sha": "new-commit-sha"}, {}

        if method == "POST" and path.endswith("/git/refs"):
            self.branch_exists = True
            self.ledger_raw = self._pending_blob
            self.blob_sha = "new-blob-sha"
            return 201, {"ref": payload["ref"]}, {}

        if method == "PUT" and path.endswith(f"/contents/{cla.LEDGER_FILE}"):
            if self.fail_first_put_409:
                self.fail_first_put_409 = False
                raise RuntimeError("GitHub API PUT failed (409): conflict")
            self.ledger_raw = base64.b64decode(payload["content"]).decode("utf-8")
            self.blob_sha = f"blob-{len(self.ledger_raw)}"
            return 200, {"content": {"sha": self.blob_sha}}, {}

        raise AssertionError(f"Unexpected API call: {method} {path}")


class ClaRuleTests(unittest.TestCase):
    def test_sha256_normalizes_crlf(self):
        with tempfile.TemporaryDirectory() as tmp:
            a = Path(tmp) / "a.md"
            b = Path(tmp) / "b.md"
            a.write_bytes(b"line1\nline2\n")
            b.write_bytes(b"line1\r\nline2\r\n")
            self.assertEqual(cla.cla_sha256(a), cla.cla_sha256(b))

    def test_signature_phrase_matching_and_anti_spoofing(self):
        self.assertTrue(rules.comment_matches_signature(rules.SIGNATURE_PHRASE))
        self.assertTrue(rules.comment_matches_signature(f"  `{rules.SIGNATURE_PHRASE.lower()}`  "))
        self.assertTrue(rules.comment_matches_signature(rules.SIGNATURE_PHRASE.rstrip(".")))
        self.assertTrue(
            rules.comment_matches_signature(f"Happy to contribute!\n\n{rules.SIGNATURE_PHRASE}\n")
        )
        # Bot's own prompt comment must never self-match.
        prompt = cla.prompt_comment("alice", "justrach/codegraff", "a" * 64)
        self.assertFalse(rules.comment_matches_signature(prompt))
        # Quoted or fenced repetitions must not count as signing.
        self.assertFalse(rules.comment_matches_signature(f"> {rules.SIGNATURE_PHRASE}"))
        self.assertFalse(rules.comment_matches_signature(f"```text\n{rules.SIGNATURE_PHRASE}\n```"))
        self.assertFalse(rules.comment_matches_signature("I agree to the CLA"))

    def test_exemptions(self):
        self.assertTrue(cla.is_exempt({"login": "justrach", "type": "User"}))
        self.assertTrue(cla.is_exempt({"login": "YXLYX", "type": "User"}))
        self.assertTrue(cla.is_exempt({"login": "dependabot[bot]", "type": "Bot"}))
        self.assertTrue(cla.is_exempt({"login": "ci-helper", "type": "Bot"}))
        self.assertFalse(cla.is_exempt({"login": "external-dev", "type": "User"}))

    def test_full_pr_open_sign_and_future_pr_flow(self):
        client = FakeGitHubClient(has_branch=False)
        cla_hash = "1" * 64
        pr1 = {
            "number": 42,
            "user": {"login": "alice", "id": 9001, "type": "User"},
            "head": {"sha": "sha-pr1"},
        }
        client.pulls[42] = pr1

        # 1. External contributor opens PR -> failure status + sticky prompt comment.
        outcome = cla.handle_event("pull_request_target", {"pull_request": pr1}, cla_hash, client)
        self.assertEqual(outcome, "unsigned:alice")
        self.assertEqual(client.statuses[-1], ("sha-pr1", {
            "state": "failure",
            "context": "CLA",
            "description": cla.status_description("unsigned", "alice", cla_hash),
            "target_url": "https://github.com/justrach/codegraff/blob/main/CLA.md"
            + rules.HOW_TO_AGREE_ANCHOR,
        }))
        self.assertEqual(len(client.comments[42]), 1)
        self.assertIn(cla.COMMENT_MARKER, client.comments[42][0]["body"])

        # 2. A DIFFERENT user comments the signing phrase -> not recorded; one
        #    reply explains that only the PR author's own comment signs.
        other_comment_event = {
            "issue": {"number": 42, "pull_request": {"url": "https://api.github.com/pulls/42"}},
            "comment": {
                "id": 500,
                "html_url": "https://github.com/justrach/codegraff/pull/42#issuecomment-500",
                "body": rules.SIGNATURE_PHRASE,
                "created_at": "2026-11-20T04:00:00Z",
                "user": {"login": "mallory", "id": 9999, "type": "User"},
            },
        }
        self.assertEqual(
            cla.handle_event("issue_comment", other_comment_event, cla_hash, client),
            "ignored:not-pr-author",
        )
        self.assertFalse(client.branch_exists)
        self.assertEqual(len(client.comments[42]), 2)
        hint = client.comments[42][1]["body"]
        self.assertIn(cla.HINT_MARKER, hint)
        self.assertIn("@mallory", hint)
        self.assertIn("@alice", hint)
        self.assertIn("doesn't sign for them", hint)

        # 3. PR author comments the signing phrase -> creates orphan ledger branch,
        #    updates sticky bot comment, and flips status to success.
        author_comment_event = {
            "issue": {"number": 42, "pull_request": {"url": "https://api.github.com/pulls/42"}},
            "comment": {
                "id": 501,
                "html_url": "https://github.com/justrach/codegraff/pull/42#issuecomment-501",
                "body": rules.SIGNATURE_PHRASE,
                "created_at": "2026-11-20T04:01:00Z",
                "user": {"login": "alice", "id": 9001, "type": "User"},
            },
        }
        self.assertEqual(
            cla.handle_event("issue_comment", author_comment_event, cla_hash, client),
            "signed:alice",
        )
        self.assertTrue(client.branch_exists)
        ledger, _ = client.load_ledger()
        self.assertTrue(cla.has_signed(ledger, 9001, cla_hash))
        self.assertEqual(client.statuses[-1][0], "sha-pr1")
        self.assertEqual(client.statuses[-1][1]["state"], "success")
        # Bot updated its sticky comments instead of posting new ones.
        self.assertEqual(len(client.comments[42]), 2)
        self.assertIn("is recorded on the `cla-signatures` branch", client.comments[42][0]["body"])
        self.assertIn("Resolved", client.comments[42][1]["body"])

        # 4. Returning contributor opens a 2nd PR (even after renaming handle!) ->
        #    verified immediately by numeric user_id, zero comment spam.
        pr2 = {
            "number": 43,
            "user": {"login": "alice-renamed", "id": 9001, "type": "User"},
            "head": {"sha": "sha-pr2"},
        }
        client.pulls[43] = pr2
        self.assertEqual(
            cla.handle_event("pull_request_target", {"pull_request": pr2}, cla_hash, client),
            "verified:alice-renamed",
        )
        self.assertEqual(client.statuses[-1][0], "sha-pr2")
        self.assertEqual(client.statuses[-1][1]["state"], "success")
        self.assertEqual(client.comments.get(43, []), [])

        # 5. If CLA.md changes in the future (new SHA-256), contributor must re-agree.
        new_cla_hash = "2" * 64
        self.assertEqual(
            cla.handle_event("pull_request_target", {"pull_request": pr2}, new_cla_hash, client),
            "unsigned:alice-renamed",
        )
        self.assertEqual(client.statuses[-1][1]["state"], "failure")

    def test_save_signature_retries_on_409_conflict(self):
        client = FakeGitHubClient(has_branch=True)
        client.fail_first_put_409 = True
        updated = client.save_signature(
            login="bob",
            user_id=777,
            cla_hash="a" * 64,
            pr_number=10,
            comment_id=11,
            comment_url="https://example.invalid/11",
            signed_at="2026-11-20T05:00:00Z",
        )
        self.assertTrue(cla.has_signed(updated, 777, "a" * 64))

    def test_licensor_pr_is_exempt_and_quiet(self):
        client = FakeGitHubClient(has_branch=True)
        pr = {
            "number": 99,
            "user": {"login": "justrach", "id": 54503978, "type": "User"},
            "head": {"sha": "sha-owner"},
        }
        outcome = cla.handle_event("pull_request_target", {"pull_request": pr}, "a" * 64, client)
        self.assertEqual(outcome, "exempt:justrach")
        self.assertEqual(client.statuses[-1][1]["state"], "success")
        self.assertEqual(client.comments.get(99, []), [])

    def test_repo_cla_md_contains_exact_signing_phrase(self):
        cla_md = SCRIPT.parent.parent / "CLA.md"
        self.assertTrue(cla_md.is_file(), f"missing {cla_md}")
        self.assertIn(rules.SIGNATURE_PHRASE, cla_md.read_text(encoding="utf-8"))


PHRASE = rules.SIGNATURE_PHRASE
ALICE = {"login": "alice", "id": 9001, "type": "User"}


def _pr(number: int = 7, author: dict | None = None) -> dict:
    return {"number": number, "user": author or ALICE, "head": {"sha": f"sha-{number}"}}


def _comment_event(body: str, user: dict, number: int = 7, cid: int = 600) -> dict:
    return {
        "issue": {"number": number, "pull_request": {"url": f"https://api.github.com/pulls/{number}"}},
        "comment": {
            "id": cid,
            "html_url": f"https://github.com/justrach/codegraff/pull/{number}#issuecomment-{cid}",
            "body": body,
            "created_at": "2026-11-21T10:00:00Z",
            "user": user,
        },
    }


class NearMissTests(unittest.TestCase):
    def test_classify_exact_signature_variants(self):
        for body in (PHRASE, PHRASE.upper(), f"  {PHRASE.rstrip('.')}  ", f"Thanks!\n\n{PHRASE}"):
            self.assertEqual(rules.classify_comment(body), ("signature", ""), body)

    def test_classify_quoted_and_fenced(self):
        self.assertEqual(rules.classify_comment(f"> {PHRASE}")[0], "quoted")
        self.assertEqual(rules.classify_comment(f">> {PHRASE}")[0], "quoted")
        self.assertEqual(rules.classify_comment(f"```\n{PHRASE}\n```")[0], "fenced")
        self.assertEqual(rules.classify_comment(f"~~~text\n{PHRASE}\n~~~")[0], "fenced")

    def test_classify_extra_truncated_altered(self):
        self.assertEqual(rules.classify_comment(f"Sure! {PHRASE} Cheers")[0], "extra")
        self.assertEqual(
            rules.classify_comment("I have read the Contributor License Agreement (CLA.md) and I hereby")[0],
            "truncated",
        )
        kind, detail = rules.classify_comment(PHRASE.replace("irrevocably ", "fully "))
        self.assertEqual(kind, "altered")
        self.assertIn("“irrevocably”", detail)
        self.assertIn("`fully`", detail)
        kind, detail = rules.classify_comment(PHRASE.replace("(CLA.md) ", ""))
        self.assertEqual(kind, "altered")
        self.assertIn("“(CLA.md)”", detail)

    def test_altered_detail_cannot_mention_or_inject(self):
        kind, detail = rules.classify_comment(PHRASE.replace("hereby", "@someone`x`"))
        self.assertEqual(kind, "altered")
        self.assertIn("`@someonex`", detail)  # inside inline code: no ping, no Markdown

    def test_classify_short_agreements(self):
        for body in ("I agree to the CLA", "signed", "Agreed.", "@justrach I accept the CLA.md terms",
                     "I have read the CLA and agree"):
            self.assertEqual(rules.classify_comment(body)[0], "short", body)

    def test_classify_unrelated(self):
        for body in ("", "LGTM", "I agree, will fix the typo", "Can you sign the release tag?",
                     "Thanks for the review on the agreement wording"):
            self.assertEqual(rules.classify_comment(body), ("none", ""), body)

    def test_bot_messages_never_count_or_hint(self):
        msgs = [
            rules.prompt_comment("alice", "justrach/codegraff", "a" * 64),
            rules.signed_comment("alice", "a" * 64),
            rules.hint_resolved_comment("alice"),
        ] + [
            rules.hint_comment(k, "d", commenter="alice", author="alice")
            for k in ("quoted", "fenced", "extra", "truncated", "altered", "short", "wrong-account")
        ]
        for msg in msgs:
            self.assertFalse(rules.comment_matches_signature(msg))
            self.assertEqual(rules.classify_comment(msg), ("none", ""))

    def test_hint_texts_are_specific(self):
        expect = {"quoted": "`>`", "fenced": "code block", "extra": "line of its own",
                  "truncated": "cut off", "short": "exact sentence"}
        for kind, needle in expect.items():
            text = rules.hint_comment(kind, "", commenter="alice", author="alice")
            self.assertIn(needle, text)
            self.assertIn(f"```text\n{PHRASE}\n```", text)
            self.assertIn("plain text", text)
        altered = rules.hint_comment("altered", "XYZ-detail", commenter="alice", author="alice")
        self.assertIn("XYZ-detail", altered)

    def test_prompt_comment_is_complete(self):
        text = rules.prompt_comment("alice", "justrach/codegraff", "b" * 64)
        self.assertTrue(text.startswith(rules.COMMENT_MARKER))
        for needle in ("Thanks for your pull request, @alice", "https://github.com/justrach/codegraff/blob/main/CLA.md",
                       f"```text\n{PHRASE}\n```", "plain text", "one-time", "re-runs by itself",
                       "bbbbbbbbbbbb"):
            self.assertIn(needle, text)

    def test_status_descriptions_fit(self):
        for state in ("exempt", "signed", "unsigned"):
            desc = rules.status_description(state, "x" * 39, "c" * 64)
            self.assertLessEqual(len(desc), 140)
        self.assertIn("CLA.md", rules.status_description("unsigned", "a", "c" * 64))

    def test_exemptions_cover_apps_but_not_lookalikes(self):
        self.assertTrue(rules.is_exempt({"login": "renovate[bot]", "type": "Bot"}))
        self.assertTrue(rules.is_exempt({"login": "some-app[bot]", "type": "User"}))
        self.assertTrue(rules.is_exempt({"login": "github-actions[bot]", "type": "Bot"}))
        self.assertFalse(rules.is_exempt({"login": "dependabot-fan", "type": "User"}))
        self.assertFalse(rules.is_exempt({"login": "helper-bot", "type": "User"}))
        self.assertFalse(rules.is_exempt(None))

    def test_find_bot_comment_ignores_humans_with_marker(self):
        comments = [
            {"id": 1, "body": f"{rules.COMMENT_MARKER} spoof", "user": {"login": "eve", "type": "User"}},
            {"id": 2, "body": f"{rules.COMMENT_MARKER} real", "user": {"login": "github-actions[bot]", "type": "Bot"}},
        ]
        self.assertEqual(rules.find_bot_comment(comments, rules.COMMENT_MARKER)["id"], 2)
        self.assertIsNone(rules.find_bot_comment(comments, rules.HINT_MARKER))

    def test_other_commit_authors(self):
        commits = [
            {"author": ALICE},
            {"author": {"login": "bob", "id": 2, "type": "User"}},
            {"author": {"login": "bob", "id": 2, "type": "User"}},
            {"author": {"login": "dependabot[bot]", "id": 3, "type": "Bot"}},
            {"author": {"login": "justrach", "id": 4, "type": "User"}},
            {"author": None},
        ]
        others, unlinked = rules.other_commit_authors(commits, ALICE["id"])
        self.assertEqual(others, [{"login": "bob", "id": 2}])
        self.assertEqual(unlinked, 1)


class FlowTests(unittest.TestCase):
    def setUp(self):
        self.client = FakeGitHubClient(has_branch=True)
        self.client.pulls[7] = _pr()
        self.hash = "d" * 64
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.summary = str(Path(tmp.name) / "summary.md")

    def _run(self, name: str, event: dict) -> str:
        return cla.handle_event(name, event, self.hash, self.client, summary_path=self.summary)

    def test_comment_forbidden_still_reports_unsigned(self):
        # Regression: a 403 on posting the comment must not crash the check.
        self.client.comment_write_error = 403
        outcome = self._run("pull_request_target", {"pull_request": _pr()})
        self.assertEqual(outcome, "unsigned:alice")
        self.assertEqual(self.client.statuses[-1][1]["state"], "failure")
        self.assertIn("CLA.md", self.client.statuses[-1][1]["target_url"])
        summary = Path(self.summary).read_text(encoding="utf-8")
        self.assertIn(PHRASE, summary)
        self.assertIn("couldn't post this as a comment", summary)
        self.assertNotIn(rules.COMMENT_MARKER, summary)

    def test_prompt_is_posted_once_and_updated_in_place(self):
        for _ in range(3):
            self._run("pull_request_target", {"pull_request": _pr()})
        self.assertEqual(len(self.client.comments[7]), 1)

    def test_near_miss_gets_one_hint_then_signature_resolves_it(self):
        self._run("pull_request_target", {"pull_request": _pr()})
        self.assertEqual(self._run("issue_comment", _comment_event(f"> {PHRASE}", ALICE)), "hint:quoted:alice")
        self.assertEqual(self._run("issue_comment", _comment_event(f"> {PHRASE}", ALICE, cid=601)), "hint:quoted:alice")
        self.assertEqual(len(self.client.comments[7]), 2)
        self.assertIn("quote", self.client.comments[7][1]["body"])
        self.assertFalse(cla.has_signed(self.client.load_ledger()[0], 9001, self.hash))
        self.assertEqual(self._run("issue_comment", _comment_event(PHRASE, ALICE, cid=602)), "signed:alice")
        self.assertTrue(cla.has_signed(self.client.load_ledger()[0], 9001, self.hash))
        self.assertEqual(self.client.statuses[-1][1]["state"], "success")
        self.assertEqual(len(self.client.comments[7]), 2)
        self.assertIn("Resolved", self.client.comments[7][1]["body"])

    def test_signature_without_prior_prompt_is_confirmed(self):
        self.assertEqual(self._run("issue_comment", _comment_event(PHRASE, ALICE)), "signed:alice")
        self.assertEqual(len(self.client.comments[7]), 1)
        self.assertIn("Thank you, @alice", self.client.comments[7][0]["body"])

    def test_near_miss_after_signing_is_silent(self):
        self._run("issue_comment", _comment_event(PHRASE, ALICE))
        before = [dict(c) for c in self.client.comments[7]]
        self.assertEqual(self._run("issue_comment", _comment_event("signed", ALICE, cid=601)), "ignored:already-signed")
        self.assertEqual(self.client.comments[7], before)

    def test_unrelated_comment_makes_no_api_calls(self):
        self.assertEqual(self._run("issue_comment", _comment_event("LGTM", ALICE)), "ignored:non-signature-comment")
        self.assertEqual(self.client.statuses, [])

    def test_unsigned_commit_authors_are_reported(self):
        bob = {"login": "bob", "id": 2, "type": "User"}
        self.client.commits[7] = [{"author": ALICE}, {"author": bob}]
        self._run("pull_request_target", {"pull_request": _pr()})
        self.assertIn("@bob also authored commits", self.client.comments[7][0]["body"])
        # Status follows the PR author: bob can't sign through someone else's PR.
        self.assertEqual(self._run("issue_comment", _comment_event(PHRASE, bob, cid=650)), "ignored:not-pr-author")
        self.assertFalse(cla.has_signed(self.client.load_ledger()[0], 2, self.hash))
        self._run("issue_comment", _comment_event(PHRASE, ALICE, cid=651))
        self.assertEqual(self.client.statuses[-1][1]["state"], "success")
        self.assertIn("@bob also authored commits", self.client.comments[7][0]["body"])

    def test_returning_contributor_gets_no_comment(self):
        self._run("issue_comment", _comment_event(PHRASE, ALICE))
        self.client.pulls[8] = _pr(8)
        self.assertEqual(self._run("pull_request_target", {"pull_request": _pr(8)}), "verified:alice")
        self.assertEqual(self.client.comments.get(8, []), [])


if __name__ == "__main__":
    unittest.main()
