#!/usr/bin/env python3
"""Release smoke for an already built macOS/Linux graff with the bundled TUI.

Usage: python3 scripts/test-bundled-tui.py path/to/graff
The child gets only fixture paths and no inherited environment or credentials.
Run the smoke in a network-disabled sandbox if socket isolation is needed.
"""

import argparse
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile


TUI_VERSION = "graff-tui 0.1.0-rebuild.1"
OLD_VERSION = "graff-tui 0.0.1"
DEMO_LABELS = (
    "Chat", "Review", "Session", "Workspace brief", "Read sample notes",
    "What should we look at next?", "Ctrl+P commands",
)


def require(condition, message):
    if not condition:
        raise SystemExit(f"bundled TUI: {message}")


def old_client(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        '#!/bin/sh\n'
        'printf "%s\\n" ran > "$0.ran"\n'
        f'printf "%s\\n" "{OLD_VERSION}"\n',
        encoding="utf-8",
    )
    path.chmod(0o700)
    return path.with_name(path.name + ".ran")


def snapshot(root):
    # Ignore atime: just reading or executing a file can change it.
    result = {}
    for path in (root, *root.rglob("*")):
        st = path.lstat()
        result[path.relative_to(root)] = (
            st.st_mode, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns,
        )
    return result


def smoke(cli, root):
    binary = root / "install" / "graff"
    binary.parent.mkdir()
    shutil.copy2(cli, binary)
    home, path, work, tmp = (root / name for name in ("home", "path", "work", "tmp"))
    for directory in (home, path, work, tmp):
        directory.mkdir()
    legacy = home / ".harness" / "tui"
    markers = {
        "sibling": old_client(binary.with_name("graff-tui")),
        "PATH": old_client(path / "graff-tui"),
        "legacy home": old_client(legacy / "0.0.1" / "bin" / "graff-tui"),
    }
    legacy_before = snapshot(legacy)
    env = {
        "HOME": str(home), "PATH": str(path), "TMPDIR": str(tmp),
        "GRAFF_NO_TELEMETRY": "1", "NO_COLOR": "1",
    }

    def run(*args, **extra_env):
        command = "graff " + " ".join(args)
        try:
            result = subprocess.run(
                [str(binary), *args], cwd=work, env={**env, **extra_env},
                stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8", timeout=15,
            )
        except subprocess.TimeoutExpired:
            raise SystemExit(f"bundled TUI: {command} timed out") from None
        require(result.returncode == 0, f"{command} exited {result.returncode}: {result.stderr.strip()}")
        return result.stdout

    version = run("--version").strip()
    require(re.fullmatch(r"graff v?\d+(?:\.\d+){2,3}(?:[-+]\S+)?", version),
            f"unexpected CLI version: {version!r}")
    home_before = snapshot(home)

    tui_version = run("tui", "--version").strip()
    for source, marker in markers.items():
        require(not marker.exists(), f"launched old client from {source}")
    require(tui_version == TUI_VERSION, f"unexpected bundled client version: {tui_version!r}")
    require(snapshot(legacy) == legacy_before, "first use changed the legacy installation")

    home_after = snapshot(home)
    executables = [rel for rel in home_after.keys() - home_before.keys()
                   if stat.S_ISREG(home_after[rel][0]) and home_after[rel][0] & stat.S_IXUSR]
    require(executables, "first use did not create a cached executable")
    for executable in executables:
        # HOME itself does not count: the cache must be private in a shared home too.
        require(any(home_after[part][0] & 0o077 == 0
                    for part in (executable, *executable.parents) if part != Path(".")),
                "cached executable is not in a private location")

    cached = snapshot(root)
    demo = run("tui", "--demo", "--plain")
    missing = [label for label in DEMO_LABELS if label not in demo]
    require(not missing, f"plain demo is missing: {', '.join(missing)}")
    require("\x1b" not in demo, "plain demo contains terminal escapes")
    require(run("tui", "--yes", "--version").strip() == TUI_VERSION,
            "repeat launch failed to reuse the bundled client with --yes")
    for source, marker in markers.items():
        require(not marker.exists(), f"launched old client from {source}")
    require(snapshot(root) == cached, "repeat launches changed cached or fixture files")

    override = root / "explicit-client"
    override_marker = old_client(override)
    require(run("tui", "--version", GRAFF_TUI_BIN=str(override)).strip() == OLD_VERSION
            and override_marker.exists(), "absolute override did not win over the bundle")
    require(snapshot(home) == home_after, "explicit override changed the home directory")
    return version


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("graff", type=Path, help="already built bundled CLI executable")
    args = parser.parse_args()
    if sys.platform not in ("darwin", "linux"):
        parser.error("the bundled TUI is only available on macOS and Linux")
    if not args.graff.is_file():
        parser.error("the graff executable does not exist")
    with tempfile.TemporaryDirectory(prefix="graff-bundled-tui-") as tmp:
        version = smoke(args.graff.resolve(), Path(tmp).resolve())
    print(f"bundled TUI: {version}, {TUI_VERSION}, offline demo, cache reuse and override passed")


if __name__ == "__main__":
    main()
