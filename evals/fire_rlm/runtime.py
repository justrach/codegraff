"""LLM runtime, vanilla tools, fire_pipe executor, and Fire RLM DB bridge."""
from __future__ import annotations

import json
import os
import re
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from dataset import Task, check_ok

DEFAULT_ENDPOINT = "https://gateway.codegraff.com/v1/chat/completions"
DEFAULT_MODEL = "deepseek-flash"
FIRE_TOOLS = ("fgrep", "ffd", "fdu", "fjq", "fawk")


@dataclass(frozen=True)
class CandidateConfig:
    name: str
    sys_prompt_files: str
    sys_prompt_db: str
    pipe_desc: str
    stdout_cap_bytes: int = 2400
    max_turns_files: int = 4
    max_turns_db: int = 3
    expose_individual_tools: bool = False
    expose_read_file: bool = True
    reasoning_effort: str | None = "minimal"
    sub_effort: str = "minimal"
    max_glob_files: int = 512


@dataclass
class Metrics:
    task_id: str
    domain: str
    split: str
    passed: bool
    answer: str
    turns: int = 0
    tool_calls: int = 0
    root_in: int = 0
    root_r: int = 0
    root_out: int = 0
    sub_in: int = 0
    sub_out: int = 0
    raw_in_root_bytes: int = 0
    elapsed_s: float = 0.0
    errors: list[str] = field(default_factory=list)

    @property
    def overall_tokens(self) -> int:
        return self.root_in + self.root_out + self.sub_in + self.sub_out


def find_fire_tools_dir() -> Path:
    env_dir = os.environ.get("GRAFF_FIRE_TOOLS")
    if env_dir:
        p = Path(env_dir)
        if (p / "fgrep").exists():
            return p
    default_dir = Path.home() / ".harness" / "tools" / "fire-tools"
    if (default_dir / "fgrep").exists():
        return default_dir
    which_fgrep = shutil.which("fgrep")
    if which_fgrep:
        return Path(which_fgrep).parent
    raise RuntimeError("fire-tools directory not found (set GRAFF_FIRE_TOOLS)")


def trim_lines(text: str, cap: int) -> str:
    data = text.encode("utf-8", errors="replace")
    if len(data) <= cap:
        return text
    lines = text.splitlines()
    out: list[str] = []
    used = 0
    dropped = 0
    for line in lines:
        need = len(line.encode("utf-8", errors="replace")) + 1
        if used + need <= cap or not out:
            out.append(line)
            used += need
        else:
            dropped += 1
    if dropped:
        out.append(f"...(+{dropped} lines truncated; refine filter/aggregation)")
    return "\n".join(out) + ("\n" if out else "")


from dsml import parse_dsml_tool_calls


def call_llm(
    api_key: str,
    messages: list[dict[str, Any]],
    *,
    model: str = DEFAULT_MODEL,
    endpoint: str = DEFAULT_ENDPOINT,
    tools: list[dict[str, Any]] | None = None,
    reasoning_effort: str | None = "minimal",
    max_tokens: int = 1200,
    timeout: int = 90,
) -> tuple[dict[str, Any], dict[str, int]]:
    payload: dict[str, Any] = {
        "model": model,
        "messages": messages,
        "max_tokens": max_tokens,
    }
    if tools:
        payload["tools"] = tools
    if reasoning_effort is not None:
        payload["reasoning_effort"] = reasoning_effort
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        endpoint,
        data=body,
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
            "User-Agent": "graff-fire-eval/1.0",
        },
        method="POST",
    )
    last_err: Exception | None = None
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                obj = json.loads(resp.read().decode("utf-8"))
            msg = obj["choices"][0]["message"]
            usage = obj.get("usage") or {}
            details = usage.get("completion_tokens_details") or {}
            return msg, {
                "in": int(usage.get("prompt_tokens") or 0),
                "out": int(usage.get("completion_tokens") or 0),
                "r": int(details.get("reasoning_tokens") or 0),
            }
        except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, KeyError) as exc:
            last_err = exc
            if isinstance(exc, urllib.error.HTTPError) and exc.code in (400, 401, 403):
                detail = exc.read().decode("utf-8", errors="replace")[:300]
                raise RuntimeError(f"LLM HTTP {exc.code}: {detail}") from exc
            time.sleep(min(8.0, 1.5 * (attempt + 1)))
    raise RuntimeError(f"LLM call failed after retries: {last_err}")


def _safe_rel(cwd: Path, rel: str) -> Path | None:
    p = (cwd / rel).resolve()
    try:
        p.relative_to(cwd.resolve())
        return p
    except ValueError:
        return None


def exec_read_file(cwd: Path, args: dict[str, Any], cap: int) -> str:
    rel = str(args.get("path", ""))
    p = _safe_rel(cwd, rel)
    if p is None or not p.is_file():
        return f"ERROR: file not found: {rel}"
    start = max(1, int(args.get("start_line") or 1))
    end = int(args.get("end_line") or (start + 199))
    lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
    slice_lines = lines[start - 1 : end]
    numbered = [f"{start + i}: {ln}" for i, ln in enumerate(slice_lines)]
    return trim_lines("\n".join(numbered), cap)


def exec_fire_pipe(fire_dir: Path, cwd: Path, args: dict[str, Any], cap: int, max_glob: int) -> str:
    stages = args.get("stages") or []
    if not isinstance(stages, list) or not (1 <= len(stages) <= 8):
        return "ERROR: stages must be 1..8 objects"
    glob_ext = args.get("glob_ext")
    glob_files: list[str] = []
    if glob_ext:
        ext = str(glob_ext).strip()
        if not re.fullmatch(r"[A-Za-z0-9._-]{1,32}", ext) or ext.startswith("-"):
            return f"ERROR: invalid glob_ext: {ext}"
        r = subprocess.run(
            [str(fire_dir / "ffd"), "-e", ext, "."],
            cwd=cwd,
            capture_output=True,
            timeout=15,
        )
        if r.returncode != 0:
            return f"ERROR: ffd failed: {r.stderr.decode('utf-8', errors='replace')[:250]}"
        glob_files = sorted(ln.strip() for ln in r.stdout.decode("utf-8", errors="replace").splitlines() if ln.strip())[:max_glob]
        if not glob_files:
            return "No files matching extension."

    stdin_bytes: bytes | None = None
    for idx, st in enumerate(stages):
        tool = st.get("tool", "")
        sargs = st.get("args")
        if tool not in FIRE_TOOLS or not isinstance(sargs, list) or not sargs:
            return f"ERROR: invalid stage {idx}"
        cmd = [str(fire_dir / tool), *[str(x) for x in sargs]]
        if idx == 0 and glob_files:
            cmd.extend(glob_files)
        try:
            r = subprocess.run(
                cmd,
                input=(stdin_bytes if stdin_bytes is not None else b""),
                cwd=cwd,
                capture_output=True,
                timeout=20,
            )
        except subprocess.TimeoutExpired:
            return f"ERROR stage {idx} ({tool}) timed out after 20s"
        is_last = idx + 1 == len(stages)
        if tool == "fgrep" and r.returncode == 1 and not r.stderr:
            if is_last:
                return r.stdout.decode("utf-8", errors="replace") if r.stdout else "No matches."
            stdin_bytes = b""
            continue
        if r.returncode != 0:
            err = r.stderr.decode("utf-8", errors="replace")[:300]
            return f"ERROR stage {idx} ({tool}) rc={r.returncode}: {err}"
        if is_last:
            text = r.stdout.decode("utf-8", errors="replace")
            return trim_lines(text, cap) if text.strip() else "No output."
        stdin_bytes = r.stdout[: 8 * 1024 * 1024]
    return ""


def _sql_ro(db_path: Path, query: str, max_bytes: int = 256 * 1024) -> str:
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        cur = con.execute(query)
        rows = cur.fetchall()
        out: list[str] = []
        used = 0
        for row in rows:
            line = "\t".join(str(c).replace("\t", " ").replace("\n", " ") for c in row)
            used += len(line) + 1
            if used > max_bytes:
                break
            out.append(line)
        return "\n".join(out) + ("\n" if out else "")
    except sqlite3.Error as exc:
        return f"SQL_ERROR: {exc}\n"
    finally:
        con.close()


def _fts_ro(db_path: Path, query: str, limit: int = 40) -> str:
    lim = max(1, min(200, int(limit)))
    safe_q = query.replace("'", "''")
    sql = (
        "SELECT e.id, e.ts, e.role, e.topic, e.body FROM events_fts f "
        "JOIN events e ON e.id = f.rowid "
        f"WHERE events_fts MATCH '{safe_q}' ORDER BY bm25(events_fts) LIMIT {lim}"
    )
    res = _sql_ro(db_path, sql)
    if res.startswith("SQL_ERROR:") or (not res.strip() and not re.search(r'\b(OR|AND|NOT)\b|"', query)):
        tokens = re.findall(r"[A-Za-z0-9_]+", query)
        if not tokens:
            return ""
        or_q = " OR ".join(f"{tok}*" if len(tok) >= 4 else tok for tok in tokens[:8])
        sql = (
            "SELECT e.id, e.ts, e.role, e.topic, e.body FROM events_fts f "
            "JOIN events e ON e.id = f.rowid "
            f"WHERE events_fts MATCH '{or_q}' ORDER BY bm25(events_fts) LIMIT {lim}"
        )
        return _sql_ro(db_path, sql)
    return res


def exec_fire_db_filter(fire_dir: Path, db_path: Path, args: dict[str, Any], cap: int) -> str:
    sql_q = str(args.get("sql") or "").strip()
    fts_q = str(args.get("query") or "").strip()
    lim = int(args.get("limit") or 40)
    rows = _sql_ro(db_path, sql_q) if sql_q else _fts_ro(db_path, fts_q, lim)
    if rows.startswith("SQL_ERROR:"):
        return rows
    data = rows.encode("utf-8", errors="replace")
    fg = str(args.get("fgrep") or "").strip()
    if fg:
        fargs = ["-iEv", "--", fg[1:]] if fg.startswith("!") else ["-iE", "--", fg]
        r = subprocess.run([str(fire_dir / "fgrep"), *fargs], input=data, capture_output=True, timeout=15)
        if r.returncode == 0:
            data = r.stdout
        elif r.returncode == 1 and not r.stderr:
            data = b""
        else:
            return f"FGREP_ERROR: {r.stderr.decode('utf-8', errors='replace')[:250]}"
    fw = str(args.get("fawk") or "").strip()
    if fw:
        r = subprocess.run([str(fire_dir / "fawk"), "-F", "\t", "--", fw], input=data, capture_output=True, timeout=15)
        if r.returncode != 0:
            return f"FAWK_ERROR: {r.stderr.decode('utf-8', errors='replace')[:250]}"
        data = r.stdout
    jq = str(args.get("fjq") or "").strip()
    if jq:
        r = subprocess.run([str(fire_dir / "fjq"), "--", jq], input=data, capture_output=True, timeout=15)
        if r.returncode != 0:
            return f"FJQ_ERROR: {r.stderr.decode('utf-8', errors='replace')[:250]}"
        data = r.stdout
    out = data.decode("utf-8", errors="replace")
    if not out.strip():
        return "No matching rows."
    return trim_lines(out, cap)


def _fire_tools_schema(cfg: CandidateConfig, mode: str) -> list[dict[str, Any]]:
    if mode == "db":
        return [{
            "type": "function",
            "function": {
                "name": "fire_rlm",
                "description": "Query/filter/aggregate SQLite events off-context using FTS5/SQL + native fgrep/fawk/fjq.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "query": {"type": "string", "description": "FTS5 BM25 query"},
                        "sql": {"type": "string", "description": "RO SQLite query (TSV)"},
                        "fgrep": {"type": "string", "description": "Regex filter (!pat drops)"},
                        "fawk": {"type": "string", "description": "Awk on TSV ($1=id,$2=ts,$3=role,$4=topic,$5=body)"},
                        "fjq": {"type": "string", "description": "jq filter"},
                        "limit": {"type": "integer", "description": "Max FTS rows (default 40)"},
                    },
                },
            },
        }]

    tools: list[dict[str, Any]] = [{
        "type": "function",
        "function": {
            "name": "fire_pipe",
            "description": cfg.pipe_desc,
            "parameters": {
                "type": "object",
                "properties": {
                    "glob_ext": {"type": "string", "description": "Optional ext (jsonl, csv, log, zig, py, json, md)"},
                    "stages": {
                        "type": "array",
                        "items": {
                            "type": "object",
                            "properties": {
                                "tool": {"type": "string", "enum": list(FIRE_TOOLS)},
                                "args": {"type": "array", "items": {"type": "string"}},
                            },
                            "required": ["tool", "args"],
                        },
                    },
                },
                "required": ["stages"],
            },
        },
    }]
    if cfg.expose_read_file:
        tools.append({
            "type": "function",
            "function": {
                "name": "read_file",
                "description": "Read a line slice of one relative file path.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "path": {"type": "string"},
                        "start_line": {"type": "integer"},
                        "end_line": {"type": "integer"},
                    },
                    "required": ["path"],
                },
            },
        })
    if cfg.expose_individual_tools:
        for nm, desc in (
            ("fgrep", "Search files: flags, pattern, path(s)."),
            ("ffd", "Find files: flags, pattern, dir."),
            ("fjq", "Query JSON/JSONL: flags, filter, file(s)."),
            ("fawk", "Text/CSV/TSV aggregation: flags, program, file(s)."),
        ):
            tools.append({
                "type": "function",
                "function": {
                    "name": nm,
                    "description": desc,
                    "parameters": {
                        "type": "object",
                        "properties": {"args": {"type": "array", "items": {"type": "string"}}},
                        "required": ["args"],
                    },
                },
            })
    return tools


def _vanilla_tools_schema(mode: str) -> list[dict[str, Any]]:
    if mode == "db":
        return [
            {
                "type": "function",
                "function": {
                    "name": "log_search",
                    "description": "Full-text search events table (FTS5).",
                    "parameters": {
                        "type": "object",
                        "properties": {"query": {"type": "string"}, "limit": {"type": "integer"}},
                        "required": ["query"],
                    },
                },
            },
            {
                "type": "function",
                "function": {
                    "name": "log_query",
                    "description": "Run read-only SQLite query against events(id,ts,role,topic,body).",
                    "parameters": {
                        "type": "object",
                        "properties": {"sql": {"type": "string"}},
                        "required": ["sql"],
                    },
                },
            },
        ]
    return [
        {
            "type": "function",
            "function": {
                "name": "list_files",
                "description": "List relative file paths in the workspace.",
                "parameters": {"type": "object", "properties": {"subdir": {"type": "string"}}},
            },
        },
        {
            "type": "function",
            "function": {
                "name": "read_file",
                "description": "Read a relative file (optional start_line/end_line).",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "path": {"type": "string"},
                        "start_line": {"type": "integer"},
                        "end_line": {"type": "integer"},
                    },
                    "required": ["path"],
                },
            },
        },
        {
            "type": "function",
            "function": {
                "name": "grep_files",
                "description": "Search regex pattern across workspace files.",
                "parameters": {
                    "type": "object",
                    "properties": {"pattern": {"type": "string"}, "path": {"type": "string"}},
                    "required": ["pattern"],
                },
            },
        },
    ]


def _run_loop(
    api_key: str,
    task: Task,
    system_prompt: str,
    tools: list[dict[str, Any]],
    dispatch: Any,
    max_turns: int,
    reasoning_effort: str | None,
    model: str = DEFAULT_MODEL,
) -> Metrics:
    t0 = time.monotonic()
    m = Metrics(task_id=task.task_id, domain=task.domain, split=task.split, passed=False, answer="")
    messages: list[dict[str, Any]] = [
        {"role": "system", "content": system_prompt},
        {"role": "user", "content": task.prompt},
    ]
    for _ in range(max_turns + 1):
        force_final = m.turns >= max_turns
        msg, u = call_llm(
            api_key,
            messages,
            model=model,
            tools=(None if force_final else tools),
            reasoning_effort=reasoning_effort,
        )
        m.root_in += u["in"]
        m.root_out += u["out"]
        m.root_r += u["r"]
        m.turns += 1
        tcalls = msg.get("tool_calls") or []
        if not tcalls and not force_final:
            parsed_dsml = parse_dsml_tool_calls(msg.get("content") or "", start_id=m.tool_calls)
            if parsed_dsml:
                tcalls = parsed_dsml
                msg = dict(msg)
                msg["tool_calls"] = parsed_dsml
                msg["content"] = ""
        if not tcalls or force_final:
            m.answer = (msg.get("content") or "").strip()
            break
        messages.append(msg)
        for tc in tcalls:
            fn = tc.get("function") or {}
            name = fn.get("name", "")
            raw_args = fn.get("arguments") or "{}"
            try:
                parsed = json.loads(raw_args) if isinstance(raw_args, str) else raw_args
            except json.JSONDecodeError:
                parsed = {}
            out = dispatch(name, parsed)
            m.tool_calls += 1
            m.raw_in_root_bytes += len(out.encode("utf-8", errors="replace"))
            messages.append({"role": "tool", "tool_call_id": tc.get("id", "t"), "content": out})
    m.elapsed_s = round(time.monotonic() - t0, 2)
    m.passed = check_ok(m.answer, task.required)
    return m


def run_vanilla(
    api_key: str,
    task: Task,
    fire_dir: Path,
    *,
    model: str = DEFAULT_MODEL,
    reasoning_effort: str | None = "minimal",
) -> Metrics:
    cap = 32_000
    if task.mode == "db":
        db_path = task.corpus_dir / "memory.db"
        sys_p = "Answer accurately using log_search and log_query on events(id,ts,role,topic,body) and events_fts. Give a concise final answer with exact values."
        def disp(name: str, args: dict[str, Any]) -> str:
            if name == "log_search":
                return trim_lines(_fts_ro(db_path, str(args.get("query", "")), int(args.get("limit") or 40)), cap)
            if name == "log_query":
                return trim_lines(_sql_ro(db_path, str(args.get("sql", ""))), cap)
            return f"Unknown tool: {name}"
        return _run_loop(api_key, task, sys_p, _vanilla_tools_schema("db"), disp, max_turns=6, reasoning_effort=reasoning_effort, model=model)

    sys_p = "Answer accurately using list_files, grep_files, and read_file on the workspace. Give a concise final answer with exact values."
    def disp_f(name: str, args: dict[str, Any]) -> str:
        if name == "list_files":
            sub = str(args.get("subdir") or ".")
            root_res = task.corpus_dir.resolve()
            base = _safe_rel(root_res, sub) or root_res
            files = sorted(str(p.resolve().relative_to(root_res)) for p in base.rglob("*") if p.is_file())
            return trim_lines("\n".join(files), cap)
        if name == "read_file":
            return exec_read_file(task.corpus_dir, args, cap)
        if name == "grep_files":
            pat = str(args.get("pattern", ""))
            sub = str(args.get("path") or ".")
            r = subprocess.run([str(fire_dir / "fgrep"), "-rnE", "--", pat, sub], cwd=task.corpus_dir, capture_output=True, timeout=15)
            return trim_lines(r.stdout.decode("utf-8", errors="replace"), cap) if r.returncode == 0 else "No matches."
        return f"Unknown tool: {name}"
    return _run_loop(api_key, task, sys_p, _vanilla_tools_schema("files"), disp_f, max_turns=8, reasoning_effort=reasoning_effort, model=model)


def run_fire(
    api_key: str,
    task: Task,
    cfg: CandidateConfig,
    fire_dir: Path,
    *,
    model: str = DEFAULT_MODEL,
    reasoning_effort: str | None = "minimal",
) -> Metrics:
    eff = reasoning_effort if reasoning_effort is not None else cfg.reasoning_effort
    if reasoning_effort == "__default__":
        eff = None
    if task.mode == "db":
        db_path = task.corpus_dir / "memory.db"
        def disp(name: str, args: dict[str, Any]) -> str:
            if name == "fire_rlm":
                return exec_fire_db_filter(fire_dir, db_path, args, cfg.stdout_cap_bytes)
            return f"Unknown tool: {name}"
        return _run_loop(api_key, task, cfg.sys_prompt_db, _fire_tools_schema(cfg, "db"), disp, max_turns=cfg.max_turns_db, reasoning_effort=eff, model=model)

    def disp_f(name: str, args: dict[str, Any]) -> str:
        if name == "fire_pipe":
            return exec_fire_pipe(fire_dir, task.corpus_dir, args, cfg.stdout_cap_bytes, cfg.max_glob_files)
        if name == "read_file":
            return exec_read_file(task.corpus_dir, args, cfg.stdout_cap_bytes)
        if name in FIRE_TOOLS:
            sargs = args.get("args") or []
            return exec_fire_pipe(fire_dir, task.corpus_dir, {"stages": [{"tool": name, "args": sargs}]}, cfg.stdout_cap_bytes, cfg.max_glob_files)
        return f"Unknown tool: {name}"
    return _run_loop(api_key, task, cfg.sys_prompt_files, _fire_tools_schema(cfg, "files"), disp_f, max_turns=cfg.max_turns_files, reasoning_effort=eff, model=model)
