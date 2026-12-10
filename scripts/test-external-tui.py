#!/usr/bin/env python3
"""Offline launcher fixture; optionally pass the original bundled archive to check bytes."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile


CACHE = Path(".harness") / "nanoui-tui"


def fixture(path, label):
    path.write_text(
        f"#!{sys.executable}\n"
        "import json, os, shutil, sys\n"
        f"print(json.dumps({{'label': {label!r}, 'args': sys.argv[1:], "
        "'pid': os.getpid(), 'stdin': sys.stdin.read(), 'engine': shutil.which('graff')}))\n"
        "print('ui-stderr', file=sys.stderr)\n"
        "sys.exit(23)\n"
    )
    path.chmod(0o755)


def run(binary, args, env):
    proc = subprocess.Popen(
        [str(binary), *args], env=env, stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        out, err = proc.communicate("ui-input", timeout=15)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.communicate()
        raise
    return proc.pid, proc.returncode, out, err


def assert_fixture(result, label, args, engine):
    pid, code, out, err = result
    assert code == 23 and err == "ui-stderr\n", (code, out, err)
    payload = json.loads(out)
    assert payload == {
        "label": label, "args": args, "pid": pid,
        "stdin": "ui-input", "engine": str(engine),
    }, payload


def check_bundle(binary, root, env, first, archive):
    _, code, out, err = first
    # A release client answers these options before any terminal or ACP setup.
    # A bundled copy of this script fixture exercises the ACP executable lookup
    # without running a real client, clipboard helper or engine.
    scripted = code == 23
    if scripted:
        assert_fixture(first, "bundled", ["--version"], binary.resolve())
    else:
        assert code == 0 and out.startswith("graff-tui ") and not err, (code, out, err)

    cache = root / CACHE
    assert stat.S_IMODE(cache.stat().st_mode) == 0o700
    (installed,) = cache.iterdir()
    assert stat.S_IMODE(installed.stat().st_mode) == 0o700
    assert len(installed.name) == 64 and all(c in "0123456789abcdef" for c in installed.name)
    client = installed / "graff-tui"
    assert stat.S_IMODE(client.stat().st_mode) == 0o700
    if archive:
        assert installed.name == hashlib.sha256(archive.read_bytes()).hexdigest()
        with tarfile.open(archive, "r:gz") as package:
            for member in package:
                if member.isfile():
                    relative = Path(*Path(member.name).parts[1:])
                    with package.extractfile(member) as expected:
                        assert (installed / relative).read_bytes() == expected.read(), relative

    before = client.stat()
    if scripted:
        flags = ["--help", "two words", "", "--ui-only-flag"]
        alias = root / "launcher-alias"
        alias.symlink_to(binary)
        assert_fixture(run(alias, ["tui", "--yes", *flags], env), "bundled", flags, binary.resolve())
    else:
        _, code, out, err = run(binary, ["tui", "--yes", "--help"], env)
        assert code == 0 and "Usage: graff-tui " in out and not err, (code, out, err)
        for doc in ("GUIDE.md", "LICENSE", "THIRD_PARTY_NOTICES.md", "third_party/licenses/Zig-MIT.txt"):
            assert (installed / doc).is_file(), doc
    after = client.stat()
    assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns)

    # Corruption cannot cause the bundled build to run either installed client.
    fixture(client, "tampered")
    client.chmod(0o700)
    _, code, out, err = run(binary, ["tui", "--version"], env)
    assert code != 0 and not out and "cannot prepare bundled graff-tui" in err, (code, out, err)
    assert list(cache.iterdir()) == [installed]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("bundle", type=Path, nargs="?", help="expected original tar.gz (optional)")
    options = parser.parse_args()
    if os.name == "nt":
        print("external TUI: POSIX exec fixture skipped on Windows")
        return
    with tempfile.TemporaryDirectory(prefix="graff-external-ui-") as tmp:
        root = Path(tmp)
        install, path_dir = root / "install", root / "path"
        install.mkdir()
        path_dir.mkdir()
        binary = install / "graff"
        shutil.copy2(options.binary.resolve(), binary)
        env = {
            "HOME": str(root), "PATH": str(path_dir),
            "GRAFF_NO_TELEMETRY": "1", "NO_COLOR": "1",
            # Forward even when engine setup would fail.
            "GRAFF_MAX_MODEL_CALLS": "not-an-engine-invocation",
        }
        sibling = install / "graff-tui"
        path_client = path_dir / "graff-tui"
        other_engine = path_dir / "graff"
        override = root / "override"
        legacy = root / ".harness" / "tui" / "0.2.10" / "bin" / "graff-tui"
        legacy.parent.mkdir(parents=True)
        for exe, label in ((sibling, "sibling"), (path_client, "path"), (legacy, "legacy"),
                           (override, "override"), (other_engine, "not-the-engine")):
            fixture(exe, label)
        original_legacy = legacy.read_bytes()

        args = ["--help", "--ui-only-flag", "two words", ""]
        override_env = dict(env, GRAFF_TUI_BIN=str(override))
        assert_fixture(run(binary, ["tui", "--yes", *args], override_env), "override", args, other_engine)
        for invalid in ("graff-tui", str(root / "missing-executable")):
            _, code, out, err = run(binary, ["tui", "--version"], dict(env, GRAFF_TUI_BIN=invalid))
            assert code != 0 and not out and "GRAFF_TUI_BIN" in err, (invalid, code, out, err)
        assert not (root / CACHE).exists(), "an explicit override must not unpack a bundle"

        first = run(binary, ["tui", "--yes", "--version"], env)
        if (root / CACHE).is_dir():
            check_bundle(binary, root, env, first, options.bundle)
            assert_fixture(run(binary, ["tui", *args], override_env), "override", args, other_engine)
            mode = "bundled precedence, private cache reuse and rejection of tampering"
        else:
            assert options.bundle is None, "expected an embedded bundle"
            assert_fixture(first, "sibling", ["--version"], other_engine)
            assert_fixture(run(binary, ["tui", *args], env), "sibling", args, other_engine)
            sibling.unlink()
            assert_fixture(run(binary, ["tui", "--yes", *args], env), "path", args, other_engine)
            path_client.unlink()
            _, code, out, err = run(binary, ["tui", "--yes"], env)
            assert code != 0 and not out and "graff-tui is not installed" in err, (code, out, err)
            assert "GRAFF_TUI_BIN" in err and not (root / CACHE).exists(), err
            mode = "sibling precedence, PATH fallback and offline missing-client guidance"
        assert legacy.read_bytes() == original_legacy
        assert not (root / ".graff").exists(), "launcher should run before engine startup"
        env.pop("GRAFF_MAX_MODEL_CALLS")
        _, code, out, err = run(binary, ["-p", "tui", "--help"], env)
        assert code == 0 and '"label"' not in out, (code, out, err)
    print(f"external TUI: {mode}, absolute override, unchanged legacy, argv/stdio/status and prompt escape passed")


if __name__ == "__main__":
    main()
