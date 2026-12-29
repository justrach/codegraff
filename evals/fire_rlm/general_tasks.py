"""10-task general engineering & writing suite (5 dev, 5 blind heldout)."""
from __future__ import annotations

import json
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

import general_fixtures_code as fc
import general_fixtures_docs as fd
import general_fixtures_write as fw

_BENCH_DIR = Path(__file__).resolve().parents[2] / "benchmarks"
if str(_BENCH_DIR) not in sys.path:
    sys.path.insert(0, str(_BENCH_DIR))

from model_shape_frontend_tasks import TASKS as FRONTEND_TASKS  # noqa: E402
from model_shape_tasks import TASKS as CODE_TASKS  # noqa: E402


@dataclass(frozen=True)
class GeneralTask:
    task_id: str
    category: str
    split: str
    prompt: str
    materialize: Callable[[Path], None]
    grade: Callable[[Path], dict[str, Any]]
    apply_reference: Callable[[Path], None] | None = None


def _wrap_model_shape(task: Any, category: str, split: str) -> GeneralTask:
    def mat(ws: Path) -> None:
        (ws / task.source_name).write_text(task.source)
        test_name = f"test_{Path(task.source_name).stem}.py"
        (ws / test_name).write_text(task.visible_tests)

    def grade(ws: Path) -> dict[str, Any]:
        test_name = f"test_{Path(task.source_name).stem}.py"
        vp = subprocess.run(
            [sys.executable, "-m", "unittest", test_name],
            cwd=ws,
            capture_output=True,
            text=True,
            timeout=20,
        )
        vis_ok = vp.returncode == 0
        hp = subprocess.run(
            [sys.executable, "-c", task.hidden_grader],
            cwd=ws,
            capture_output=True,
            text=True,
            timeout=20,
        )
        hid_ok = False
        hid_msg = (hp.stderr or hp.stdout)[-250:]
        if hp.returncode == 0 and hp.stdout.strip():
            try:
                data = json.loads(hp.stdout.strip().splitlines()[-1])
                bad = {k: v for k, v in data.items() if v is not True}
                hid_ok = not bad
                hid_msg = "ok" if hid_ok else json.dumps(bad)[:250]
            except Exception as exc:
                hid_msg = f"bad grader output: {exc}"
        return {
            "visible_ok": vis_ok,
            "hidden_ok": hid_ok,
            "passed": vis_ok and hid_ok,
            "detail": f"vis={vis_ok} hid={hid_msg}",
        }

    return GeneralTask(
        task_id=task.name,
        category=category,
        split=split,
        prompt=task.request.strip(),
        materialize=mat,
        grade=grade,
        apply_reference=None,
    )


def build_general_tasks() -> list[GeneralTask]:
    return [
        # dev (5 categories)
        GeneralTask("edit_token_bucket", "code_repair", "dev", fc.TOKEN_BUCKET_PROMPT, fc.mat_token_bucket, fc.grade_token_bucket, fc.ref_token_bucket),
        GeneralTask("refactor_config_key", "refactor", "dev", fc.REFACTOR_CONFIG_PROMPT, fc.mat_refactor_config, fc.grade_refactor_config, fc.ref_refactor_config),
        GeneralTask("write_cli_diff_tool", "greenfield_write", "dev", "Read `SPEC.md` and implement both required files cleanly.", fw.mat_cli_diff, fw.grade_cli_diff, fw.ref_cli_diff),
        GeneralTask("write_incident_postmortem", "doc_synthesis", "dev", fd.POSTMORTEM_PROMPT, fd.mat_postmortem, fd.grade_postmortem, fd.ref_postmortem),
        _wrap_model_shape(FRONTEND_TASKS[0], "frontend_ui", "dev"),
        # blind heldout (5 categories)
        _wrap_model_shape(CODE_TASKS[0], "code_repair", "heldout"),
        GeneralTask("refactor_error_code", "refactor", "heldout", fc.REFACTOR_ERROR_PROMPT, fc.mat_refactor_error, fc.grade_refactor_error, fc.ref_refactor_error),
        GeneralTask("write_markdown_toc", "greenfield_write", "heldout", "Read `SPEC.md` and implement both required files cleanly.", fw.mat_md_toc, fw.grade_md_toc, fw.ref_md_toc),
        GeneralTask("write_migration_rfc", "doc_synthesis", "heldout", fd.RFC_PROMPT, fd.mat_migration_rfc, fd.grade_migration_rfc, fd.ref_migration_rfc),
        _wrap_model_shape(FRONTEND_TASKS[1], "frontend_ui", "heldout"),
    ]
