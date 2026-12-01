"""Pure rules for the CLA check: signature matching, near-miss hints, signers,
and the text of the bot comment, commit status, and job summary.

No network and no environment access here, so everything is unit-testable
(see scripts/check_cla_test.py). scripts/check-cla.py does the GitHub I/O.
"""

from __future__ import annotations

import difflib
import hashlib
from pathlib import Path
import re

SIGNATURE_PHRASE = (
    "I have read the Contributor License Agreement (CLA.md) "
    "and I hereby irrevocably agree to its terms."
)
LEDGER_BRANCH = "cla-signatures"
LEDGER_FILE = "signatures.json"
STATUS_CONTEXT = "CLA"
COMMENT_MARKER = "<!-- cla-check -->"
HINT_MARKER = "<!-- cla-check:hint -->"
BOT_MARKERS = (COMMENT_MARKER, HINT_MARKER)
EXEMPT_LOGINS = frozenset({"justrach", "yxlyx"})
# GitHub anchor of CLA.md section 7 ("Irrevocability, Scope & How to Agree").
HOW_TO_AGREE_ANCHOR = "#7-irrevocability-scope--how-to-agree"


def cla_sha256(cla_path: Path) -> str:
    """Return the SHA-256 hex digest of CLA.md with normalized LF endings."""
    raw = cla_path.read_bytes().replace(b"\r\n", b"\n")
    return hashlib.sha256(raw).hexdigest()


def cla_url(repo: str, branch: str = "main", *, how_to_agree: bool = False) -> str:
    url = f"https://github.com/{repo}/blob/{branch}/CLA.md"
    return url + HOW_TO_AGREE_ANCHOR if how_to_agree else url


def is_exempt(user: dict | None) -> bool:
    """Return True for repository Licensors and automated accounts.

    Automated accounts are recognised only by what GitHub itself asserts: the
    account `type` is "Bot" (every GitHub App, e.g. dependabot[bot],
    renovate[bot], github-actions[bot]) or the login carries the `[bot]`
    suffix, which human logins cannot contain. Names that merely look like a
    bot ("foo-bot") are NOT exempt, since anyone can register such a login.
    """
    if not isinstance(user, dict):
        return False
    login = str(user.get("login") or "").strip().lower()
    if login in EXEMPT_LOGINS or login.endswith("[bot]"):
        return True
    return str(user.get("type") or "") == "Bot"


def normalize_line(line: str) -> str:
    """Normalize whitespace, optional outer quotes/backticks, and trailing punctuation."""
    text = line.strip()
    while len(text) >= 2 and text[0] == text[-1] and text[0] in ("`", '"', "'"):
        text = text[1:-1].strip()
    text = re.sub(r"\s+", " ", text).rstrip(".!").strip()
    return text.lower()


_TARGET_NORMALIZED = normalize_line(SIGNATURE_PHRASE)
_TARGET_WORDS = _TARGET_NORMALIZED.split()
_PHRASE_WORDS = SIGNATURE_PHRASE.rstrip(".").split()


def _iter_lines(body: str):
    """Yield (zone, stripped_line) with zone in {"plain", "quote", "fence"}."""
    in_fence = False
    for raw_line in body.splitlines():
        stripped = raw_line.strip()
        if stripped.startswith("```") or stripped.startswith("~~~"):
            in_fence = not in_fence
            continue
        if not stripped:
            continue
        if in_fence:
            yield "fence", stripped
        elif stripped.startswith(">"):
            yield "quote", stripped.lstrip("> \t")
        else:
            yield "plain", stripped


def is_bot_comment_body(body: str) -> bool:
    return any(marker in body for marker in BOT_MARKERS)


def comment_matches_signature(body: str) -> bool:
    """Return True if a human comment contains the exact CLA signing sentence.

    Ignores our own bot comments, Markdown blockquotes (`>`), and fenced code
    blocks, so quoting the instructions can never sign.
    """
    if not body or is_bot_comment_body(body):
        return False
    return any(
        zone == "plain" and normalize_line(line) == _TARGET_NORMALIZED
        for zone, line in _iter_lines(body)
    )


_CLA_REFERENCE = re.compile(r"\bcla\b|cla\.md|contributor (license|assignment)|license agreement")
_AGREE_WORD = re.compile(r"\b(agree|agreed|agreeing|accept|accepted|sign|signed|signing)\b")
_BARE_AGREEMENTS = frozenset(
    {
        "i agree", "agree", "agreed", "i accept", "accepted", "accept", "signed",
        "sign", "i sign", "i have signed", "i've signed", "i signed",
    }
)


def _first_word_difference(got: str) -> tuple[str, str]:
    """Return (expected word, written word) at the first word that differs."""
    got_words = got.split()
    for index, expected in enumerate(_TARGET_WORDS):
        written = got_words[index] if index < len(got_words) else ""
        if written != expected:
            return _PHRASE_WORDS[index], written
    extra = got_words[len(_TARGET_WORDS)] if len(got_words) > len(_TARGET_WORDS) else ""
    return "", extra


def _safe_snippet(text: str) -> str:
    """Render a commenter's word inside inline code: no mentions, no Markdown."""
    cleaned = re.sub(r"[`\r\n]", "", text)[:40]
    return f"`{cleaned}`" if cleaned else "nothing"


def classify_comment(body: str) -> tuple[str, str]:
    """Classify a comment as a signature, a near-miss attempt, or unrelated.

    Returns (kind, detail). kind is one of:
      "signature" - the exact sentence on a plain line (this, and only this, signs);
      "quoted"    - the exact sentence, but only inside a `>` blockquote;
      "fenced"    - the exact sentence, but only inside a fenced code block;
      "extra"     - the sentence plus other text on the same line;
      "truncated" - the start of the sentence, cut off;
      "altered"   - close to the sentence but with different words;
      "short"     - a short "I agree to the CLA"/"signed"-style reply;
      "none"      - not an attempt to sign.
    detail is a human-readable description of the difference ("" if none).
    """
    if not body or is_bot_comment_body(body):
        return "none", ""
    zones = {"quote": False, "fence": False}
    best_ratio, best_line = 0.0, ""
    extra_line = truncated_line = ""
    for zone, line in _iter_lines(body):
        normalized = normalize_line(line)
        if normalized == _TARGET_NORMALIZED:
            if zone == "plain":
                return "signature", ""
            zones[zone] = True
            continue
        if zone != "plain":
            continue
        if _TARGET_NORMALIZED in normalized:
            extra_line = normalized
        elif len(normalized) >= 25 and _TARGET_NORMALIZED.startswith(normalized):
            truncated_line = normalized
        elif len(normalized) >= 30:
            ratio = difflib.SequenceMatcher(None, normalized, _TARGET_NORMALIZED).ratio()
            if ratio > best_ratio:
                best_ratio, best_line = ratio, normalized
    if zones["quote"]:
        return "quoted", "the sentence is inside a quote (a line starting with `>`)"
    if zones["fence"]:
        return "fenced", "the sentence is inside a code block"
    if extra_line:
        return "extra", "the sentence shares its line with other text"
    if truncated_line:
        return "truncated", "the sentence is cut off before its end"
    if best_ratio >= 0.75:
        expected, written = _first_word_difference(best_line)
        if expected:
            detail = f"the first difference is at the word “{expected}” (you wrote {_safe_snippet(written)})"
        else:
            detail = f"there is extra text after the sentence (starting with {_safe_snippet(written)})"
        return "altered", detail
    short = re.sub(r"@[\w-]+", "", body).strip()
    short = normalize_line(short)
    if len(short) <= 160 and (
        short in _BARE_AGREEMENTS or (_AGREE_WORD.search(short) and _CLA_REFERENCE.search(short))
    ):
        return "short", "a short agreement can't be recorded; the exact sentence is required"
    return "none", ""


# --- ledger -----------------------------------------------------------------


def empty_ledger() -> dict:
    return {"version": 1, "signatures": []}


def has_signed(ledger: dict, user_id: int, cla_hash: str) -> bool:
    for entry in ledger.get("signatures") or []:
        if (
            isinstance(entry, dict)
            and entry.get("user_id") == user_id
            and entry.get("cla_sha256") == cla_hash
        ):
            return True
    return False


def record_signature(
    ledger: dict,
    *,
    login: str,
    user_id: int,
    cla_hash: str,
    pr_number: int,
    comment_id: int,
    comment_url: str,
    signed_at: str,
) -> tuple[dict, bool]:
    """Idempotently append a contributor signature entry to the ledger."""
    if has_signed(ledger, user_id, cla_hash):
        return ledger, False
    updated = {
        "version": int(ledger.get("version") or 1),
        "signatures": list(ledger.get("signatures") or []),
    }
    updated["signatures"].append(
        {
            "login": login,
            "user_id": user_id,
            "cla_sha256": cla_hash,
            "pr_number": pr_number,
            "comment_id": comment_id,
            "comment_url": comment_url,
            "signed_at": signed_at,
        }
    )
    return updated, True


def find_author_signature_comment(comments: list[dict], author_id: int) -> dict | None:
    for comment in comments:
        user = comment.get("user") or {}
        if user.get("id") == author_id and comment_matches_signature(str(comment.get("body") or "")):
            return comment
    return None


def find_bot_comment(comments: list[dict], marker: str) -> dict | None:
    """Return our own marker comment. Only Bot accounts count, so a human who
    pastes the marker into their own comment can't get it overwritten."""
    for comment in comments:
        user = comment.get("user") or {}
        if marker in str(comment.get("body") or "") and str(user.get("type") or "") == "Bot":
            return comment
    return None


def other_commit_authors(commits: list[dict], pr_author_id: int) -> tuple[list[dict], int]:
    """Return (accounts other than the PR author that authored commits, number
    of commits whose author email is not linked to any GitHub account).

    Exempt accounts (licensors, bots) are skipped. Committers are ignored on
    purpose: for web edits and rebases the committer is GitHub or a maintainer.
    `Co-authored-by:` trailers carry only a name and email, so they can't be
    matched to an account and are not counted here.
    """
    seen: dict[int, dict] = {}
    unlinked = 0
    for commit in commits:
        author = commit.get("author")
        if not isinstance(author, dict) or author.get("id") is None:
            unlinked += 1
            continue
        if author.get("id") == pr_author_id or is_exempt(author):
            continue
        seen.setdefault(int(author["id"]), {"login": str(author.get("login") or ""), "id": int(author["id"])})
    return list(seen.values()), unlinked


# --- messages ---------------------------------------------------------------

_HEADING = "### Contributor License Agreement"


def _sign_block(login: str) -> str:
    return (
        "**To sign**, post a new comment on this pull request containing exactly this "
        "sentence (the copy button on the box copies just the sentence):\n\n"
        f"```text\n{SIGNATURE_PHRASE}\n```\n\n"
        "- Post it as plain text. A quoted (`>`) or code-formatted copy doesn't count, so "
        "that quoting these instructions can never sign for anyone.\n"
        f"- It has to come from the pull request author's own account (@{login}).\n"
    )


def _others_block(pending: list[dict], unlinked: int) -> str:
    parts = []
    if pending:
        names = ", ".join(f"@{u['login']}" for u in pending)
        parts.append(
            f"**Other commit authors.** {names} also authored commits in this pull request "
            "and haven't signed this version of `CLA.md`. The check only records a signature "
            "from a pull request's author, so a maintainer needs to confirm these before merging."
        )
    if unlinked:
        plural = "s have an author email" if unlinked != 1 else " has an author email"
        parts.append(
            f"{unlinked} commit{plural} that isn't linked to a GitHub account, so the check "
            "can't match it to a signature. If it's yours, add that email to your GitHub "
            "account; otherwise a maintainer will follow up."
        )
    return "\n\n".join(parts)


def prompt_comment(
    login: str,
    repo: str,
    cla_hash: str,
    *,
    branch: str = "main",
    pending: list[dict] | None = None,
    unlinked: int = 0,
) -> str:
    others = _others_block(pending or [], unlinked)
    return (
        f"{COMMENT_MARKER}\n{_HEADING}\n\n"
        f"Thanks for your pull request, @{login}! Before it can be merged, we need your "
        f"agreement to the [Contributor Assignment and License Agreement (`CLA.md`)]"
        f"({cla_url(repo, branch)}) (revision `{cla_hash[:12]}`). Under `CLA.md`, "
        f"contributions are irrevocably assigned to the repository's Licensors and become "
        f"part of the project governed by `LICENSE`, so please read it first.\n\n"
        f"{_sign_block(login)}"
        "- It's one-time: once signed, this and your future pull requests pass "
        "automatically (until `CLA.md` itself changes).\n"
        "- The check re-runs by itself when you comment, so there's no need to push again.\n"
        + (f"\n{others}\n" if others else "")
    )


def signed_comment(
    login: str, cla_hash: str, *, pending: list[dict] | None = None, unlinked: int = 0
) -> str:
    others = _others_block(pending or [], unlinked)
    return (
        f"{COMMENT_MARKER}\n{_HEADING}\n\n"
        f"Thank you, @{login}! Your agreement to `CLA.md` (revision `{cla_hash[:12]}`) is "
        f"recorded on the `{LEDGER_BRANCH}` branch and covers this and your future pull requests."
        + (f"\n\n{others}" if others else "")
    )


def hint_comment(kind: str, detail: str, *, commenter: str, author: str) -> str:
    """The one-time reply to a near-miss, or to the sentence from another account."""
    if kind == "wrong-account":
        return (
            f"{HINT_MARKER}\n@{commenter}, thanks! A CLA signature only counts when the pull "
            f"request's author (@{author}) posts the sentence from their own account, so this "
            f"comment doesn't sign for them, and it isn't recorded for you either. If you want "
            f"to contribute yourself, you'll be asked to sign on your own pull request."
        )
    reason = {
        "quoted": "it's inside a quote (a line starting with `>`), and quoted text never signs",
        "fenced": "it's inside a code block, and code blocks never sign",
        "extra": "the sentence needs to be on a line of its own, with nothing else on that line",
        "truncated": "the sentence looks cut off before its end",
        "altered": f"it's close but not exact: {detail}",
        "short": "a short reply like “I agree” can't be recorded; the agreement needs the exact sentence",
    }.get(kind, detail or "it isn't the exact sentence")
    return (
        f"{HINT_MARKER}\n@{commenter}, it looks like you're trying to sign the CLA, but that "
        f"comment didn't count: {reason}.\n\n"
        f"Please post this as a new comment in plain text (or edit that comment to it):\n\n"
        f"```text\n{SIGNATURE_PHRASE}\n```\n\n"
        f"Letter case, spacing, and the final full stop don't matter; the words do."
    )


def hint_resolved_comment(login: str) -> str:
    return f"{HINT_MARKER}\nResolved: @{login}'s CLA signature is recorded."


def status_description(state: str, login: str, cla_hash: str) -> str:
    if state == "exempt":
        return "Repository licensor or bot (CLA exempt)"
    if state == "signed":
        return f"CLA signed by @{login} ({cla_hash[:12]})"[:140]
    return "Not signed yet: read CLA.md, then post the sign sentence as a PR comment (Details)"


SUMMARY_COMMENT_FAILED = (
    "> Note: the check couldn't post this as a comment on the pull request "
    "(see the job log). The `CLA` status still links to `CLA.md`."
)


def summary_markdown(body: str) -> str:
    """Job-summary version of a bot message (markers stripped)."""
    text = body
    for marker in BOT_MARKERS:
        text = text.replace(marker, "")
    return text.strip() + "\n"
