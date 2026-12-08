#!/usr/bin/env python3
"""Turn local DeepSWE run traces into a publishable, scrubbed tree.

  python3 scrub_traces.py --src <runs dir> [--label L] [--date YYYY-MM-DD] [--dest DIR]
  python3 scrub_traces.py --self-test

<runs dir> is fh_run.py's run layout: <arm>/<task>/{events.jsonl, meta.json, patch.diff,
grade.json, stderr.txt, graff-state/...}. The output (default
graff-evals/frontier-harness/runs/<date>-<label>/) is:

  <arm>/<task>/events.jsonl.gz   full --json event stream (root; worker roll-ups are its agent_usage events)
  <arm>/<task>/patch.diff        the graded patch (.graff/ scratch already stripped by fh_run)
  <arm>/<task>/grade.json        grade_swe.py row
  <arm>/<task>/meta.json         fh_run.py row (arm, binary version, model, wall, tokens, ...)
  <arm>/<task>/stderr.txt.gz     graff's stderr
  <arm>/<task>/state/<path>.gz   graff's own state from the container (per-worker traces, reports)

Every text file is scrubbed: local paths and the home directory, the local username,
hostname and git identity, email addresses, account/org/user/session/request/response
ids, UUIDs, long hex ids, JWTs, bearer/basic auth, cookies, known API-key shapes,
secret-named assignments and environment dumps, plus the literal values of any local
credential files and *_API_KEY/*_TOKEN environment variables (read in memory, never
printed). After scrubbing, the same detectors run again over every output line; any hit
fails the run (exit 1) with file:line and the detector name, never the matched text, and
nothing is moved to --dest. Event streams are gzipped. Total size is printed, with a
warning above 20 MB for the run set.
"""
from __future__ import annotations

import argparse
import getpass
import gzip
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
WARN_BYTES = 20 * 1024 * 1024
PLACEHOLDER = re.compile(r"<(?:REDACTED(?::[a-z-]+)?|EMAIL|UUID|ID|HEX|USER|HOST|HOME|LOCAL)>")
SAFE_EMAIL_DOMAINS = re.compile(r"@(?:[A-Za-z0-9-]+\.)*(?:example\.(?:com|org|net)|test|invalid|localhost)$", re.I)
COMMON_NAMES = {"root", "admin", "user", "runner", "ubuntu", "test", "debian", "node", "app", "graff"}

# (name, pattern, replacement). Replacements never contain text a detector matches.
RULES: list[tuple[str, re.Pattern, object]] = [
    ("private-key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.S),
     "<REDACTED:private-key>"),
    ("jwt", re.compile(r"\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*"), "<REDACTED:jwt>"),
    ("auth-header", re.compile(r"(?i)(\b(?:proxy-)?authorization\b[\"']?\s*[:=]\s*[\"']?)(?:(?:bearer|basic|token)\s+)?"
                               r"(?!<)[^\s\"',}\\]+"), r"\1<REDACTED>"),
    ("bearer", re.compile(r"(?i)\b(bearer|basic)\s+(?!<)[A-Za-z0-9._~+/=-]{8,}"), r"\1 <REDACTED>"),
    ("cookie", re.compile(r"(?i)(\b(?:set-)?cookie\b[\"']?\s*[:=](?!\s*[\"']?<REDACTED>)\s*[\"']?)[^\"\n\\]{4,}"), r"\1<REDACTED>"),
    ("api-key", re.compile(r"\b(?:sk-(?:ant-)?[A-Za-z0-9_-]{16,}|cg_sk_[A-Za-z0-9_-]{8,}|xai-[A-Za-z0-9]{20,}"
                           r"|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|A[KS]IA[0-9A-Z]{16}"
                           r"|AIza[0-9A-Za-z_-]{35}|xox[abprs]-[A-Za-z0-9-]{10,}|glpat-[A-Za-z0-9_-]{20,}"
                           r"|npm_[A-Za-z0-9]{36}|hf_[A-Za-z0-9]{30,}|oaiapp_[A-Za-z0-9_-]{6,})"), "<REDACTED:key>"),
    # name = value where the name says secret and the value looks like one (letters AND digits, 16+).
    ("secret-assignment", re.compile(
        r"(?i)(\b[A-Za-z0-9_.-]*(?:api[_-]?key|secret|token|passw(?:or)?d|credential|private[_-]?key)s?\b"
        r"[\"']?\s*[:=]\s*[\"']?)(?=[A-Za-z0-9_./+=-]*\d)(?=[A-Za-z0-9_./+=-]*[A-Za-z])[A-Za-z0-9_./+=-]{16,}"),
     r"\1<REDACTED>"),
    ("secret-env", re.compile(r"\b([A-Z][A-Z0-9_]*(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIALS?|COOKIE|AUTH|BEARER)"
                              r"[A-Z0-9_]*)=(?!<)([^\s\"'\\]+)"), r"\1=<REDACTED>"),
    ("identity-env", re.compile(r"\b(HOSTNAME|USER|LOGNAME|USERNAME|MAIL|SUDO_USER)=(?!<)([^\s\"'\\]+)"), r"\1=<REDACTED>"),
    ("id-field", re.compile(
        r"(?i)([\"']?\b(?:chatgpt_account_id|account_id|accountId|org_id|orgId|organization_id|"
        r"user_id|userId|session_id|sessionId|request_id|requestId|response_id|responseId|x-request-id|"
        r"openai-organization)\b[\"']?\s*[:=]\s*[\"']?)(?!<)([^\"',}\s\\]{4,})"), r"\1<REDACTED>"),
    ("prefixed-id", re.compile(r"\b(?:resp|req|msg|chatcmpl|sess|session|conv|thread|org|user|acct|account|proj)"
                               r"[_-](?=[A-Za-z0-9]*\d)[A-Za-z0-9]{12,}\b"), "<ID>"),
    ("uuid", re.compile(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"), "<UUID>"),
    ("email", re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}\b"), None),  # see _email
    ("local-path", re.compile(r"(?:/private)?/(?:var/folders|tmp/claude-\d+)/[^\s\"'\\:]*"), "<LOCAL>"),
    ("home-path", re.compile(r"(/(?:Users|home))/(?!<)[^/\s\"'\\]+"), r"\1/<USER>"),
    ("windows-home", re.compile(r"(?i)\b([A-Z]:\\{1,2}Users\\{1,2})(?!<)[^\\\s\"']+"), r"\1<USER>"),
    ("long-hex", re.compile(r"\b[0-9a-f]{32,}\b"), None),  # see _hex (allowlist)
]
# Environment dumps: 6+ NAME=value lines, either JSON-escaped inside one line (a tool
# result in an event) or as consecutive physical lines (stderr, state files).
ENV_ESCAPED = re.compile(r"(\\n[A-Z_][A-Z0-9_]{1,}=)(?!<)((?:(?!\\n)[^\"\\])*)")
ENV_PHYSICAL = re.compile(r"^([A-Z_][A-Z0-9_]{1,}=)(?!<)(.*)$")
ENV_MIN = 6


def redact_env_dumps(text: str) -> str:
    lines = text.splitlines(keepends=True)
    for i, line in enumerate(lines):
        if len(ENV_ESCAPED.findall(line)) >= ENV_MIN:
            lines[i] = ENV_ESCAPED.sub(lambda m: m.group(1) + "<REDACTED:env>", line)
    i = 0
    while i < len(lines):
        j = i
        while j < len(lines) and ENV_PHYSICAL.match(lines[j].rstrip("\r\n")):
            j += 1
        if j - i >= ENV_MIN:
            for k in range(i, j):
                end = lines[k][len(lines[k].rstrip("\r\n")):]
                lines[k] = ENV_PHYSICAL.sub(lambda m: m.group(1) + "<REDACTED:env>", lines[k].rstrip("\r\n")) + end
        i = max(j, i + 1)
    return "".join(lines)


class Scrubber:
    def __init__(self, literals: dict[str, str] | None = None, hex_allow: set[str] | None = None):
        # literal -> placeholder. Longest first so a home dir wins over the bare username.
        self.literals = sorted(((k, v) for k, v in (literals or {}).items() if k), key=lambda kv: -len(kv[0]))
        self.literal_res = [(re.compile(re.escape(k), re.I), v) for k, v in self.literals]
        self.hex_allow = hex_allow or set()

    def _email(self, m: re.Match) -> str:
        return m.group(0) if SAFE_EMAIL_DOMAINS.search(m.group(0)) else "<EMAIL>"

    def _hex(self, m: re.Match) -> str:
        return m.group(0) if m.group(0) in self.hex_allow else "<HEX>"

    def scrub(self, text: str) -> str:
        for rx, ph in self.literal_res:
            text = rx.sub(ph, text)
        text = redact_env_dumps(text)
        for name, rx, rep in RULES:
            if name == "email":
                text = rx.sub(self._email, text)
            elif name == "long-hex":
                text = rx.sub(self._hex, text)
            else:
                text = rx.sub(rep, text)
        return text

    def findings(self, text: str) -> list[tuple[int, str]]:
        """(line, detector) for anything that still looks sensitive. Never returns the text."""
        hits = []
        for i, line in enumerate(text.splitlines(), 1):
            if len(ENV_ESCAPED.findall(line)) >= ENV_MIN:
                hits.append((i, "env-dump"))
            for rx, _ in self.literal_res:
                if rx.search(line):
                    hits.append((i, "literal"))
            for name, rx, _ in RULES:
                for m in rx.finditer(line):
                    s = m.group(0)
                    if PLACEHOLDER.fullmatch(s) or (name == "email" and SAFE_EMAIL_DOMAINS.search(s)) \
                            or (name == "long-hex" and s in self.hex_allow):
                        continue
                    if name in ("home-path", "windows-home") and s.endswith("<USER>"):
                        continue
                    # A replaced value leaves "<name>=<REDACTED>"; the lookaheads skip it.
                    hits.append((i, name))
                    break
        return hits


# ── what counts as local identity ───────────────────────────────────────────

def _git(key: str) -> str:
    try:
        return subprocess.run(["git", "config", "--get", key], capture_output=True, text=True, timeout=10).stdout.strip()
    except Exception:
        return ""


def _cred_values(obj, out: set[str]) -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            if isinstance(v, str) and len(v) >= 12 and re.search(r"(?i)token|key|secret|account|subject|email|client|host", k):
                out.add(v)
            else:
                _cred_values(v, out)
    elif isinstance(obj, list):
        for v in obj:
            _cred_values(v, out)


def local_literals(extra: list[str] = ()) -> dict[str, str]:
    """Literal strings that must not appear in published traces, mapped to placeholders.
    Credential values are read in memory only; they are never printed or written."""
    lit: dict[str, str] = {}
    home = os.path.expanduser("~")
    if home and home not in ("/", "/root"):
        lit[home] = "<HOME>"
    for name in {getpass.getuser(), os.environ.get("USER", ""), _git("user.name")}:
        if name and len(name) >= 4 and name.lower() not in COMMON_NAMES:
            lit[name] = "<USER>"
    email = _git("user.email")
    if email:
        lit[email] = "<EMAIL>"
    host = socket.gethostname()
    for h in {host, host.split(".")[0]}:
        if h and len(h) >= 4 and h.lower() not in COMMON_NAMES and h != "localhost":
            lit[h] = "<HOST>"
    creds = [Path(home) / ".codex/auth.json", Path(home) / ".graff/credentials/chatgpt-new.json",
             Path(home) / ".xai/credentials/graff-oauth.json", Path(home) / ".openai/credentials/graff-oauth.json",
             Path(home) / ".kimi/credentials/graff-oauth.json"]
    secrets: set[str] = set()
    for p in creds:
        try:
            _cred_values(json.loads(p.read_bytes()), secrets)
        except Exception:
            pass
    for k, v in os.environ.items():
        if re.search(r"(?:API_KEY|TOKEN|SECRET|PASSWORD)$", k) and len(v) >= 12:
            secrets.add(v)
    for s in secrets:
        lit[s] = "<REDACTED:credential>"
    for s in extra:
        if s:
            lit[s] = "<REDACTED>"
    return lit


def hex_allowlist(src: Path) -> set[str]:
    """Public hashes worth keeping: task base commits and the sha256 fields fh_run/grade_swe computed."""
    allow: set[str] = set()
    for p in list(src.rglob("meta.json")) + list(src.rglob("grade.json")):
        try:
            obj = json.loads(p.read_text())
        except Exception:
            continue
        for k, v in obj.items():
            if isinstance(v, str) and (k.endswith("sha256") or k == "base_commit"):
                allow.add(v)
    try:
        sys.path.insert(0, str(HERE))
        import fh_arms
        pack = Path(fh_arms.staging_paths().task_pack) / "tasks"
        for t in pack.glob("*/task.toml"):
            m = re.search(r'base_commit_hash\s*=\s*"([0-9a-f]{40})"', t.read_text())
            if m:
                allow.add(m.group(1))
    except Exception:
        pass
    return allow


# ── tree copy ───────────────────────────────────────────────────────────────

def _read_text(p: Path) -> str | None:
    data = p.read_bytes()
    if b"\0" in data[:8192]:
        return None  # binary: not published
    return data.decode("utf-8", errors="replace")


def _write(path: Path, text: str, gz: bool) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    data = text.encode("utf-8")
    if gz:
        with open(path, "wb") as f, gzip.GzipFile(fileobj=f, mode="wb", mtime=0, filename="") as g:
            g.write(data)
    else:
        path.write_bytes(data)


_SESSION_IN_PATH = re.compile(r"session-\d+-\d+")
_LONG_HEX = re.compile(r"[0-9a-f]{16,}")


def publish_rel(rel: str) -> str:
    """Drop session ids and long hex names from an output path.

    Content scrubbing does not see archive member names, so a session id in
    a filename would be published as-is.
    """
    return _LONG_HEX.sub("redacted", _SESSION_IN_PATH.sub("session-redacted", rel))


def plan(src: Path) -> list[tuple[Path, str, bool]]:
    """(source file, relative output path, gzip?) for every file to publish."""
    out = []
    for arm in sorted(p for p in src.iterdir() if p.is_dir()):
        for task in sorted(p for p in arm.iterdir() if p.is_dir()):
            rel = f"{arm.name}/{task.name}"
            for name, dest, gz in (("events.jsonl", "events.jsonl.gz", True), ("stdout.txt", "stdout.txt.gz", True),
                                   ("stderr.txt", "stderr.txt.gz", True), ("patch.diff", "patch.diff", False),
                                   ("grade.json", "grade.json", False), ("meta.json", "meta.json", False)):
                if (task / name).is_file():
                    out.append((task / name, f"{rel}/{dest}", gz))
            state = task / "graff-state"
            if state.is_dir():
                for f in sorted(state.rglob("*")):
                    if f.is_file() and not re.search(r"(?i)credential|auth|\.sock$|\.lock$", str(f.relative_to(state))):
                        out.append((f, f"{rel}/state/{f.relative_to(state)}.gz", True))
    return out


def scrub_tree(src: Path, dest: Path, scrubber: Scrubber) -> tuple[int, list[str], int]:
    """Write the scrubbed tree to dest. Returns (files, findings, bytes)."""
    findings, n = [], 0
    for f, rel, gz in plan(src):
        rel = publish_rel(rel)
        text = _read_text(f)
        if text is None:
            continue
        clean = scrubber.scrub(text)
        for line, det in scrubber.findings(clean):
            findings.append(f"{rel}:{line}: {det}")
        _write(dest / rel, clean, gz)
        n += 1
    size = sum(p.stat().st_size for p in dest.rglob("*") if p.is_file())
    return n, findings, size


def check_tree(dest: Path, scrubber: Scrubber) -> list[str]:
    """Re-scan an output tree as published (gz members decompressed)."""
    out = []
    for p in sorted(dest.rglob("*")):
        if not p.is_file():
            continue
        rel = str(p.relative_to(dest))
        if _SESSION_IN_PATH.search(rel) or _LONG_HEX.search(rel):
            out.append(f"{rel}:0: identifier-in-path")
        data = gzip.decompress(p.read_bytes()) if p.suffix == ".gz" else p.read_bytes()
        for line, det in scrubber.findings(data.decode("utf-8", errors="replace")):
            out.append(f"{rel}:{line}: {det}")
    return out


def default_label(src: Path) -> str:
    for m in sorted(src.glob("*/*/meta.json")):
        try:
            model = json.loads(m.read_text()).get("model") or ""
        except Exception:
            continue
        if model:
            return re.sub(r"[^A-Za-z0-9._-]", "-", model.rsplit("/", 1)[-1])
    return "run"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--src", help="fh_run runs dir holding <arm>/<task>/ (default FH_RUNS or FH_STAGE/runs)")
    ap.add_argument("--label", help="run-set label (default: the root model's name, as patches/<model>/)")
    ap.add_argument("--date", default=time.strftime("%Y-%m-%d"))
    ap.add_argument("--dest", help="default graff-evals/frontier-harness/runs/<date>-<label>")
    ap.add_argument("--deny", action="append", default=[], help="extra literal that must not be published")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args(argv)
    if a.self_test:
        import unittest
        sys.path.insert(0, str(HERE))
        suite = unittest.defaultTestLoader.loadTestsFromName("test_scrub_traces")
        return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1
    if not a.src:
        sys.path.insert(0, str(HERE))
        import fh_arms
        a.src = fh_arms.runs_root()
    src = Path(a.src)
    if not src.is_dir():
        print(f"no runs dir at {src}", file=sys.stderr)
        return 2
    label = a.label or default_label(src)
    dest = Path(a.dest) if a.dest else HERE / "runs" / f"{a.date}-{label}"
    if dest.exists():
        print(f"{dest} exists; pick another --label/--date or remove it", file=sys.stderr)
        return 2
    scrubber = Scrubber(local_literals(a.deny), hex_allowlist(src))
    work = Path(tempfile.mkdtemp(prefix="scrub-traces-"))
    n, findings, size = scrub_tree(src, work, scrubber)
    findings += check_tree(work, scrubber)
    if findings:
        print(f"FAIL: {len(set(findings))} location(s) still match after scrubbing; nothing was moved to {dest}",
              file=sys.stderr)
        for f in sorted(set(findings))[:200]:
            print("  " + f, file=sys.stderr)
        print(f"scrubbed copy kept for inspection at {work}", file=sys.stderr)
        return 1
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(work), str(dest))
    print(f"wrote {n} files to {dest}  total {size / 1048576:.2f} MB")
    if size > WARN_BYTES:
        print(f"WARNING: run set is {size / 1048576:.1f} MB, over the 20 MB guideline", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
