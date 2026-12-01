"""PTY ready point for scripts/bench-startup.py: the interactive line REPL's
first `›` prompt on a real terminal, the moment a user can start typing.

Nothing is typed. Once the prompt is drawn the runner sends Ctrl-D (EOF on an
empty line ends the REPL) and times the exit; a REPL that does not leave
within the deadline is killed and reported.
"""
from __future__ import annotations

import fcntl
import os
import pty
import select
import struct
import sys
import termios
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bench_startup_lib import LIVE, BenchError, clock, reap_group  # noqa: E402
from pty_harness import PROMPT_RE, terminal_text  # noqa: E402

ROWS, COLS = 40, 200


def run_pty(argv, env, cwd, timeout):
    """Spawn under a fresh PTY and stamp the first drawn `›` prompt line."""
    started = clock()
    pid, fd = pty.fork()
    if pid == 0:  # child: own session (pty.fork), so killpg(pid) reaps its group
        try:
            os.chdir(cwd)
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
            os.execve(argv[0], argv, env)
        finally:
            os._exit(127)
    LIVE.add(pid)
    raw = bytearray()
    ready_at = None
    deadline = time.monotonic() + timeout
    try:
        while ready_at is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            readable, _, _ = select.select([fd], [], [], remaining)
            if not readable:
                break
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            raw.extend(chunk)
            if PROMPT_RE.search(terminal_text(bytes(raw))):
                ready_at = clock()
        if ready_at is not None:
            os.write(fd, b"\x04")
            end = time.monotonic() + min(timeout, 5.0)
            while time.monotonic() < end:
                done, _ = os.waitpid(pid, os.WNOHANG)[0], None
                if done:
                    break
                readable, _, _ = select.select([fd], [], [], 0.02)
                if readable:
                    try:
                        chunk = os.read(fd, 65536)
                    except OSError:
                        chunk = b""
                    raw.extend(chunk)
            else:
                reap_group(pid)
                raise BenchError(f"{' '.join(argv[1:])}: REPL did not exit after Ctrl-D")
            ended = clock()
        else:
            reap_group(pid)
            text = terminal_text(bytes(raw))[-1200:]
            raise BenchError(f"{' '.join(argv[1:])}: no `›` prompt within {timeout}s\n{text}")
    finally:
        reap_group(pid)
        try:
            os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            pass
        os.close(fd)
    lines = [(0, "err", line.rstrip("\r")) for line in bytes(raw).decode(errors="replace").split("\n")]
    return {"started": started, "ready_ms": (ready_at - started) / 1e6,
            "wall_ms": (ended - started) / 1e6, "cpu_ms": 0.0, "rc": 0, "lines": lines}
