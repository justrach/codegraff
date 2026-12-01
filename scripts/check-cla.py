#!/usr/bin/env python3
"""Verify and record one-time Contributor License Agreement (CLA.md) signatures.

Runs on `pull_request_target` and `issue_comment` from the default branch only
(never executing untrusted pull-request code). Tracks signatures by immutable
GitHub numeric user ID and the SHA-256 digest of `CLA.md` on the orphan
`cla-signatures` branch (`signatures.json`), and reports status via the `CLA`
commit status on the pull request's head commit.

The commit status and the job summary are the source of truth; the sticky bot
comment and near-miss hints are best effort, so a comment that can't be posted
never hides the result or the signing instructions.

Usage: check-cla.py [--cla PATH] [--event PATH] [--event-name NAME] [--dry-run]
"""

from __future__ import annotations

import argparse
import base64
import json
import os
from pathlib import Path
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parent))

from cla_rules import (  # noqa: E402  (scripts/ is on sys.path above)
    COMMENT_MARKER,
    HINT_MARKER,
    LEDGER_BRANCH,
    LEDGER_FILE,
    STATUS_CONTEXT,
    SUMMARY_COMMENT_FAILED,
    cla_sha256,
    cla_url,
    classify_comment,
    empty_ledger,
    find_author_signature_comment,
    find_bot_comment,
    has_signed,
    hint_comment,
    hint_resolved_comment,
    is_exempt,
    other_commit_authors,
    prompt_comment,
    record_signature,
    signed_comment,
    status_description,
    summary_markdown,
)


class GitHubAPIError(RuntimeError):
    """A failed GitHub REST call; `code` is the HTTP status."""

    def __init__(self, message: str, code: int):
        super().__init__(message)
        self.code = code


class GitHubClient:
    """Minimal stdlib GitHub REST client for CLA status, comments, and ledger."""

    def __init__(
        self,
        repo: str,
        token: str,
        api_base: str = "https://api.github.com",
        *,
        default_branch: str = "main",
    ):
        self.repo = repo
        self.token = token
        self.api_base = api_base.rstrip("/")
        self.default_branch = default_branch

    def request(
        self,
        method: str,
        path: str,
        payload: dict | None = None,
        *,
        allow_404: bool = False,
    ) -> tuple[int, dict | list | None, dict[str, str]]:
        url = path if path.startswith("http") else f"{self.api_base}{path}"
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        req.add_header("Accept", "application/vnd.github+json")
        req.add_header("X-GitHub-Api-Version", "2022-11-28")
        req.add_header("User-Agent", "cla-check")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read().decode("utf-8")
                headers = {k.lower(): v for k, v in resp.headers.items()}
                return resp.status, (json.loads(raw) if raw else None), headers
        except urllib.error.HTTPError as exc:
            if allow_404 and exc.code == 404:
                return 404, None, {}
            body = exc.read().decode("utf-8", errors="replace")
            # On a 403 GitHub names the permission the endpoint wanted; log it.
            accepted = exc.headers.get("X-Accepted-GitHub-Permissions") if exc.headers else None
            hint = f" [accepted permissions: {accepted}]" if accepted else ""
            raise GitHubAPIError(
                f"GitHub API {method} {path} failed ({exc.code}): {body}{hint}", exc.code
            ) from exc

    def get_pull(self, pr_number: int) -> dict:
        _, data, _ = self.request("GET", f"/repos/{self.repo}/pulls/{pr_number}")
        assert isinstance(data, dict)
        return data

    def _paginate(self, path: str, limit: int = 1000) -> list[dict]:
        items: list[dict] = []
        next_url: str | None = path
        while next_url and len(items) < limit:
            _, data, headers = self.request("GET", next_url)
            if isinstance(data, list):
                items.extend(data)
            m = re.search(r'<([^>]+)>;\s*rel="next"', headers.get("link", ""))
            next_url = m.group(1) if m else None
        return items

    def list_comments(self, pr_number: int) -> list[dict]:
        return self._paginate(f"/repos/{self.repo}/issues/{pr_number}/comments?per_page=100")

    def list_pull_commits(self, pr_number: int) -> list[dict]:
        # GitHub returns at most 250 commits here; plenty for a CLA check.
        return self._paginate(f"/repos/{self.repo}/pulls/{pr_number}/commits?per_page=100", 250)

    def upsert_bot_comment(
        self,
        pr_number: int,
        body: str,
        comments: list[dict] | None = None,
        *,
        marker: str = COMMENT_MARKER,
    ) -> None:
        """Edit our marker comment in place, or post it once."""
        existing = comments if comments is not None else self.list_comments(pr_number)
        mine = find_bot_comment(existing, marker)
        if mine is not None:
            if mine.get("body") != body:
                self.request(
                    "PATCH", f"/repos/{self.repo}/issues/comments/{mine['id']}", {"body": body}
                )
                mine["body"] = body
            return
        _, created, _ = self.request(
            "POST", f"/repos/{self.repo}/issues/{pr_number}/comments", {"body": body}
        )
        if comments is not None and isinstance(created, dict):
            comments.append(created)

    def try_upsert_bot_comment(
        self,
        pr_number: int,
        body: str,
        comments: list[dict] | None = None,
        *,
        marker: str = COMMENT_MARKER,
    ) -> bool:
        """Best-effort upsert: log and return False instead of failing the check."""
        try:
            self.upsert_bot_comment(pr_number, body, comments, marker=marker)
            return True
        except (GitHubAPIError, OSError) as exc:
            print(
                f"cla-check: warning: could not post or update the CLA comment on #{pr_number}; "
                f"the commit status and job summary still carry the result and how to sign. "
                f"Cause: {exc}",
                file=sys.stderr,
            )
            return False

    def set_status(self, sha: str, state: str, description: str) -> None:
        self.request(
            "POST",
            f"/repos/{self.repo}/statuses/{sha}",
            {
                "state": state,
                "context": STATUS_CONTEXT,
                "description": description[:140],
                "target_url": cla_url(self.repo, self.default_branch, how_to_agree=True),
            },
        )

    def load_ledger(self) -> tuple[dict, str | None]:
        ref = urllib.parse.quote(LEDGER_BRANCH, safe="")
        status, data, _ = self.request(
            "GET",
            f"/repos/{self.repo}/contents/{LEDGER_FILE}?ref={ref}",
            allow_404=True,
        )
        if status == 404 or not isinstance(data, dict):
            return empty_ledger(), None
        decoded = base64.b64decode(data["content"]).decode("utf-8")
        return json.loads(decoded), str(data["sha"])

    def _ensure_ledger_branch(self, initial_content: str) -> bool:
        """Create the orphan ledger branch if absent. Returns True if newly created."""
        ref = urllib.parse.quote(LEDGER_BRANCH, safe="")
        status, _, _ = self.request("GET", f"/repos/{self.repo}/git/ref/heads/{ref}", allow_404=True)
        if status != 404:
            return False
        _, blob, _ = self.request(
            "POST",
            f"/repos/{self.repo}/git/blobs",
            {"content": initial_content, "encoding": "utf-8"},
        )
        _, tree, _ = self.request(
            "POST",
            f"/repos/{self.repo}/git/trees",
            {
                "tree": [
                    {
                        "path": LEDGER_FILE,
                        "mode": "100644",
                        "type": "blob",
                        "sha": blob["sha"],
                    }
                ]
            },
        )
        _, commit, _ = self.request(
            "POST",
            f"/repos/{self.repo}/git/commits",
            {
                "message": "chore(cla): initialize CLA signature ledger",
                "tree": tree["sha"],
                "parents": [],
            },
        )
        self.request(
            "POST",
            f"/repos/{self.repo}/git/refs",
            {"ref": f"refs/heads/{LEDGER_BRANCH}", "sha": commit["sha"]},
        )
        return True

    def save_signature(
        self,
        *,
        login: str,
        user_id: int,
        cla_hash: str,
        pr_number: int,
        comment_id: int,
        comment_url: str,
        signed_at: str,
    ) -> dict:
        for attempt in range(3):
            ledger, blob_sha = self.load_ledger()
            updated, changed = record_signature(
                ledger,
                login=login,
                user_id=user_id,
                cla_hash=cla_hash,
                pr_number=pr_number,
                comment_id=comment_id,
                comment_url=comment_url,
                signed_at=signed_at,
            )
            if not changed:
                return updated
            rendered = json.dumps(updated, indent=2) + "\n"
            if blob_sha is None:
                if self._ensure_ledger_branch(rendered):
                    return updated
            payload = {
                "message": f"chore(cla): record CLA signature for @{login} (#{pr_number})",
                "content": base64.b64encode(rendered.encode("utf-8")).decode("ascii"),
                "branch": LEDGER_BRANCH,
            }
            if blob_sha is not None:
                payload["sha"] = blob_sha
            try:
                self.request("PUT", f"/repos/{self.repo}/contents/{LEDGER_FILE}", payload)
                return updated
            except RuntimeError as exc:
                if "(409)" in str(exc) and attempt < 2:
                    continue
                raise
        raise RuntimeError("Failed to update CLA signature ledger after retries")


def write_summary(path: str | None, text: str) -> None:
    """Append Markdown to the job summary ($GITHUB_STEP_SUMMARY), if available."""
    if not path:
        return
    try:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(text.rstrip("\n") + "\n\n")
    except OSError as exc:
        print(f"cla-check: warning: could not write the job summary: {exc}", file=sys.stderr)


def _save_from_comment(
    client: GitHubClient, *, author: dict, cla_hash: str, pr_number: int, comment: dict
) -> None:
    client.save_signature(
        login=str(author["login"]),
        user_id=int(author["id"]),
        cla_hash=cla_hash,
        pr_number=pr_number,
        comment_id=int(comment["id"]),
        comment_url=str(comment.get("html_url") or ""),
        signed_at=str(comment.get("updated_at") or comment.get("created_at") or ""),
    )


def _pending_commit_authors(
    client: GitHubClient, pr_number: int, author_id: int, ledger: dict, cla_hash: str
) -> tuple[list[dict], int]:
    """Other accounts with commits in the PR that haven't signed (best effort)."""
    try:
        commits = client.list_pull_commits(pr_number)
    except (GitHubAPIError, OSError) as exc:
        print(f"cla-check: warning: could not list commits of #{pr_number}: {exc}", file=sys.stderr)
        return [], 0
    others, unlinked = other_commit_authors(commits, author_id)
    return [u for u in others if not has_signed(ledger, u["id"], cla_hash)], unlinked


def evaluate_pr(
    pr: dict,
    cla_hash: str,
    client: GitHubClient,
    *,
    dry_run: bool = False,
    summary_path: str | None = None,
    announce: bool = False,
) -> str:
    """Set the CLA status for a pull request and keep its sticky comment current.

    `announce` posts the "signed" confirmation even if no prompt comment exists
    (used right after a signature comment).
    """
    pr_number = int(pr["number"])
    author = pr.get("user") or {}
    head_sha = str(pr["head"]["sha"])
    login = str(author.get("login") or "")
    if is_exempt(author):
        write_summary(summary_path, f"CLA: @{login} is a repository licensor or bot; no signature needed.")
        if not dry_run:
            client.set_status(head_sha, "success", status_description("exempt", login, cla_hash))
        return f"exempt:{login}"

    user_id = int(author["id"])
    ledger, _ = client.load_ledger()
    signed = has_signed(ledger, user_id, cla_hash)
    comments = client.list_comments(pr_number)
    if not signed:
        sig_comment = find_author_signature_comment(comments, user_id)
        if sig_comment is not None:
            if not dry_run:
                _save_from_comment(
                    client, author=author, cla_hash=cla_hash, pr_number=pr_number, comment=sig_comment
                )
            signed = True
    pending, unlinked = _pending_commit_authors(client, pr_number, user_id, ledger, cla_hash)

    if signed:
        body = signed_comment(login, cla_hash, pending=pending, unlinked=unlinked)
        write_summary(summary_path, summary_markdown(body))
        if not dry_run:
            client.set_status(head_sha, "success", status_description("signed", login, cla_hash))
            # Returning contributors get no comment unless there is one to update
            # or other commit authors to report.
            if announce or pending or find_bot_comment(comments, COMMENT_MARKER) is not None:
                if not client.try_upsert_bot_comment(pr_number, body, comments):
                    write_summary(summary_path, SUMMARY_COMMENT_FAILED)
            if find_bot_comment(comments, HINT_MARKER) is not None:
                client.try_upsert_bot_comment(
                    pr_number, hint_resolved_comment(login), comments, marker=HINT_MARKER
                )
        return f"verified:{login}"

    body = prompt_comment(
        login, client.repo, cla_hash, branch=client.default_branch, pending=pending, unlinked=unlinked
    )
    # Summary first, then status: neither depends on being allowed to comment.
    write_summary(summary_path, summary_markdown(body))
    if not dry_run:
        client.set_status(head_sha, "failure", status_description("unsigned", login, cla_hash))
        if not client.try_upsert_bot_comment(pr_number, body, comments):
            write_summary(summary_path, SUMMARY_COMMENT_FAILED)
    return f"unsigned:{login}"


def handle_comment(
    event: dict,
    cla_hash: str,
    client: GitHubClient,
    *,
    dry_run: bool = False,
    summary_path: str | None = None,
) -> str:
    """Record a signature from the PR author, or reply once to a near-miss."""
    issue = event.get("issue") or {}
    if not issue.get("pull_request"):
        return "ignored:non-pr-issue"
    comment = event.get("comment") or {}
    commenter = comment.get("user") or {}
    if is_exempt(commenter):
        return "ignored:exempt-commenter"
    kind, detail = classify_comment(str(comment.get("body") or ""))
    if kind == "none":
        return "ignored:non-signature-comment"

    pr_number = int(issue["number"])
    pr = client.get_pull(pr_number)
    author = pr.get("user") or {}
    login = str(author.get("login") or "")
    if is_exempt(author):
        return "ignored:exempt-author"

    if commenter.get("id") != author.get("id"):
        if kind == "signature":
            hint = hint_comment(
                "wrong-account", "", commenter=str(commenter.get("login") or ""), author=login
            )
            write_summary(summary_path, summary_markdown(hint))
            if not dry_run:
                client.try_upsert_bot_comment(pr_number, hint, marker=HINT_MARKER)
        return "ignored:not-pr-author"

    if kind == "signature":
        if dry_run:
            return f"dry-run:sign:{login}:{pr['head']['sha']}"
        _save_from_comment(client, author=author, cla_hash=cla_hash, pr_number=pr_number, comment=comment)
        evaluate_pr(pr, cla_hash, client, summary_path=summary_path, announce=True)
        return f"signed:{login}"

    ledger, _ = client.load_ledger()
    if has_signed(ledger, int(author["id"]), cla_hash):
        return "ignored:already-signed"
    hint = hint_comment(kind, detail, commenter=login, author=login)
    write_summary(summary_path, summary_markdown(hint))
    if not dry_run:
        client.try_upsert_bot_comment(pr_number, hint, marker=HINT_MARKER)
    evaluate_pr(pr, cla_hash, client, dry_run=dry_run, summary_path=summary_path)
    return f"hint:{kind}:{login}"


def handle_event(
    event_name: str,
    event: dict,
    cla_hash: str,
    client: GitHubClient,
    *,
    dry_run: bool = False,
    summary_path: str | None = None,
) -> str:
    """Process a GitHub webhook event payload. Returns a short outcome string."""
    if event_name == "issue_comment":
        return handle_comment(event, cla_hash, client, dry_run=dry_run, summary_path=summary_path)
    if event_name in ("pull_request", "pull_request_target"):
        pr = event.get("pull_request") or {}
        return evaluate_pr(pr, cla_hash, client, dry_run=dry_run, summary_path=summary_path)
    return f"ignored:event:{event_name}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify and record CLA.md signatures on PRs.")
    parser.add_argument("--cla", default="CLA.md", help="Path to CLA.md (default: CLA.md)")
    parser.add_argument("--event", default=os.environ.get("GITHUB_EVENT_PATH", ""))
    parser.add_argument("--event-name", default=os.environ.get("GITHUB_EVENT_NAME", ""))
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)

    cla_path = Path(args.cla)
    if not cla_path.is_file():
        print(f"error: CLA file not found: {cla_path}", file=sys.stderr)
        return 2
    if not args.event or not Path(args.event).is_file():
        print("error: GITHUB_EVENT_PATH is required", file=sys.stderr)
        return 2
    token = os.environ.get("GITHUB_TOKEN", "")
    if not token and not args.dry_run:
        print("error: GITHUB_TOKEN is required", file=sys.stderr)
        return 2

    event = json.loads(Path(args.event).read_text(encoding="utf-8"))
    cla_hash = cla_sha256(cla_path)
    default_branch = str((event.get("repository") or {}).get("default_branch") or "main")
    client = GitHubClient(args.repo, token, default_branch=default_branch)
    outcome = handle_event(
        args.event_name,
        event,
        cla_hash,
        client,
        dry_run=args.dry_run,
        summary_path=os.environ.get("GITHUB_STEP_SUMMARY") or None,
    )
    print(f"cla-check: {outcome}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
