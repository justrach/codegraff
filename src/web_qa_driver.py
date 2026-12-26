"""Headless Chromium CDP driver for the native `web_qa` tool (stdlib only)."""

from __future__ import annotations

import base64
import glob
import hashlib
import http.server
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path

_TYPES = {
    ".html": "text/html; charset=utf-8", ".htm": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8", ".js": "text/javascript; charset=utf-8",
    ".mjs": "text/javascript; charset=utf-8", ".json": "application/json",
    ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
    ".gif": "image/gif", ".webp": "image/webp", ".svg": "image/svg+xml",
    ".ico": "image/x-icon", ".woff": "font/woff", ".woff2": "font/woff2",
    ".ttf": "font/ttf", ".otf": "font/otf",
}

# Fonts loaded and one-shot entrance animations finished, or 1.5 s, so a shot
# never catches a half-faded hero. Endless and paused animations are not waited on.
_SETTLE_JS = """Promise.race([
  Promise.all([document.fonts.ready, ...document.getAnimations()
    .filter((a) => a.playState === "running" && a.effect && isFinite(a.effect.getComputedTiming().endTime))
    .map((a) => a.finished.catch(() => 0))]),
  new Promise((r) => setTimeout(r, 1500)),
]).then(() => 0)"""

# Walk the page once so lazy images load and reveal-on-scroll content shows.
_SCROLL_JS = """(async () => {
  const step = Math.max(200, Math.round(innerHeight * 0.7));
  for (let y = 0, n = 0; y < document.documentElement.scrollHeight && n < 40; y += step, n++) {
    scrollTo({ top: y, behavior: "instant" });
    await new Promise((r) => setTimeout(r, 50));
  }
  scrollTo({ top: 0, behavior: "instant" });
  await new Promise((r) => setTimeout(r, 50));
})()"""

_FONT_PROBES = ("h1", "h2", "p", "button", "code")
_SYSTEM_FONTS = {"system-ui", "-apple-system", "blinkmacsystemfont", "serif", "sans-serif", "monospace", "cursive", "fantasy", "math", "emoji", "inherit"}

PHONE_MAX_WIDTH = 767
MAX_PARTS = 4


def find_chrome():
    for env_key in ("GRAFF_CHROME", "CHROME_PATH", "CHROMIUM_PATH"):
        cand = os.environ.get(env_key)
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    mac_paths = [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        "/Applications/Arc.app/Contents/MacOS/Arc",
    ]
    for p in mac_paths:
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    for name in ("google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "microsoft-edge", "msedge", "brave-browser"):
        found = shutil.which(name)
        if found:
            return found
    home = Path.home()
    patterns = [
        str(home / "Library/Caches/ms-playwright/chromium-*/chrome-mac*/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"),
        str(home / "Library/Caches/ms-playwright/chromium-*/chrome-mac*/Chromium.app/Contents/MacOS/Chromium"),
        str(home / ".cache/ms-playwright/chromium-*/chrome-linux*/chrome"),
    ]
    shared = os.environ.get("PLAYWRIGHT_BROWSERS_PATH", "")
    if os.path.isabs(shared):
        patterns.append(os.path.join(shared, "chromium-*/chrome-linux*/chrome"))
    for pat in patterns:
        matches = sorted(glob.glob(pat), reverse=True)
        for m in matches:
            if os.path.isfile(m) and os.access(m, os.X_OK):
                return m
    return None


def start_local_server(file_path: Path):
    root = file_path.parent.resolve()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            raw_path = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path).lstrip("/")
            parts = [p for p in raw_path.split("/") if p]
            if raw_path == "favicon.ico" and not (root / raw_path).is_file():
                self.send_response(204)  # the browser asks by itself; not a page defect
                self.end_headers()
                return
            if not parts or any(p.startswith(".") or p == ".." or "\\" in p for p in parts):
                self.send_error(404)
                return
            target = root.joinpath(*parts).resolve()
            if (target != root and root not in target.parents) or not target.is_file():
                self.send_error(404)
                return
            ctype = _TYPES.get(target.suffix.lower(), "application/octet-stream")
            data = target.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    httpd.daemon_threads = True
    threading.Thread(target=httpd.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
    url = f"http://127.0.0.1:{httpd.server_port}/{urllib.parse.quote(file_path.name)}"
    return httpd, url


class CdpClient:
    def __init__(self, ws_url: str, deadline: float):
        u = urllib.parse.urlsplit(ws_url)
        host = u.hostname or "127.0.0.1"
        port = u.port or 80
        path = u.path + (f"?{u.query}" if u.query else "")
        self.sock = socket.create_connection((host, port), timeout=max(1.0, deadline - time.monotonic()))
        self.buf = bytearray()
        self.next_id = 1
        self.events = []
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(req.encode("ascii"))
        head = self._read_until(b"\r\n\r\n", deadline)
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise RuntimeError("CDP WebSocket upgrade failed")
        expected = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
        if expected not in head:
            raise RuntimeError("CDP WebSocket handshake mismatch")

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass

    def _read_exact(self, n: int, deadline: float) -> bytes:
        while len(self.buf) < n:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("CDP read timed out")
            self.sock.settimeout(rem)
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("CDP socket closed")
            self.buf.extend(chunk)
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def _read_until(self, marker: bytes, deadline: float) -> bytes:
        while True:
            idx = self.buf.find(marker)
            if idx != -1:
                end = idx + len(marker)
                out = bytes(self.buf[:end])
                del self.buf[:end]
                return out
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("CDP handshake timed out")
            self.sock.settimeout(rem)
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("CDP socket closed during handshake")
            self.buf.extend(chunk)

    def _send_frame(self, opcode: int, payload: bytes):
        mask = os.urandom(4)
        header = bytearray([0x80 | opcode])
        length = len(payload)
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask)
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        self.sock.sendall(bytes(header) + masked)

    def _recv_message(self, deadline: float):
        chunks = []
        while True:
            b1, b2 = self._read_exact(2, deadline)
            fin = (b1 & 0x80) != 0
            opcode = b1 & 0x0F
            masked = (b2 & 0x80) != 0
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._read_exact(2, deadline))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._read_exact(8, deadline))[0]
            mask = self._read_exact(4, deadline) if masked else None
            payload = self._read_exact(length, deadline)
            if mask:
                payload = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
            if opcode == 0x8:
                raise ConnectionError("CDP closed connection")
            if opcode == 0x9:
                self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:
                continue
            chunks.append(payload)
            if fin:
                return json.loads(b"".join(chunks).decode("utf-8"))

    def call(self, method: str, params=None, deadline: float = 0.0):
        cid = self.next_id
        self.next_id += 1
        msg = {"id": cid, "method": method}
        if params is not None:
            msg["params"] = params
        self._send_frame(0x1, json.dumps(msg).encode("utf-8"))
        while True:
            try:
                resp = self._recv_message(deadline)
            except (TimeoutError, socket.timeout):
                raise TimeoutError(f"timed out waiting for the browser ({method})") from None
            if resp.get("id") == cid:
                if "error" in resp:
                    raise RuntimeError(f"CDP {method}: {resp['error'].get('message', resp['error'])}")
                return resp.get("result", {})
            if "method" in resp:
                self.events.append(resp)

    def pump(self, duration_s: float, stop_event: str | None = None, deadline: float = 0.0):
        until = min(time.monotonic() + duration_s, deadline)
        while True:
            if stop_event and any(e.get("method") == stop_event for e in self.events):
                return True
            rem = until - time.monotonic()
            if rem <= 0:
                return False
            try:
                msg = self._recv_message(min(until, time.monotonic() + rem))
                if "method" in msg:
                    self.events.append(msg)
            except (TimeoutError, socket.timeout):
                return False


# How Chrome says this machine gives it no sandbox: it runs as root, or user
# namespaces are off, as in most containers.
_NO_SANDBOX = re.compile(r"without --no-sandbox|No usable sandbox|SUID sandbox helper|Failed to move to new namespace")


class ChromeExited(RuntimeError):
    def __init__(self, lines):
        # A crash trace may follow the reason, so look at every line kept.
        self.no_sandbox = any(_NO_SANDBOX.search(line) for line in lines)
        super().__init__("Headless Chrome exited early: " + " | ".join(lines[-4:]))


def _launch_chrome(chrome_bin: str, user_dir: str, deadline: float):
    """Returns (process, port, sandboxed). The sandbox is given up only after Chrome refuses to start with it."""
    try:
        return (*_start_chrome(chrome_bin, user_dir, deadline, []), True)
    except ChromeExited as exc:
        if not exc.no_sandbox:
            raise
    return (*_start_chrome(chrome_bin, user_dir, deadline, ["--no-sandbox"]), False)


def _start_chrome(chrome_bin: str, user_dir: str, deadline: float, extra):
    # Stay in the driver's process group so graff's SIGTERM/SIGKILL of the
    # Python leader also reaps Chrome helpers (#2059). Do not start_new_session.
    proc = subprocess.Popen(
        [
            chrome_bin,
            "--headless=new",
            "--disable-gpu",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-networking",
            "--disable-extensions",
            "--hide-scrollbars",
            "--mute-audio",
            # The profile is thrown away. Asking the OS keychain for its cookie
            # key can wait on a prompt no one sees, and no page loads until then.
            "--use-mock-keychain",
            "--password-store=basic",
            "--remote-debugging-port=0",
            f"--user-data-dir={user_dir}",
            *extra,
            "about:blank",
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    port_holder = [None]
    err_lines = []

    def _reader():
        assert proc.stderr is not None
        for raw in proc.stderr:
            line = raw.decode("utf-8", errors="replace").strip()
            if len(err_lines) < 60:
                err_lines.append(line)
            m = re.search(r"DevTools listening on ws://[^:/]+:(\d+)/", line)
            if m and port_holder[0] is None:
                port_holder[0] = int(m.group(1))

    t = threading.Thread(target=_reader, daemon=True)
    t.start()
    while port_holder[0] is None:
        if proc.poll() is not None:
            t.join(timeout=0.5)
            raise ChromeExited(err_lines)
        if time.monotonic() > deadline:
            raise TimeoutError("Timed out waiting for headless Chrome DevTools port")
        time.sleep(0.03)
    return proc, port_holder[0]


def _pick_page_ws(port: int, deadline: float) -> str:
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=2) as r:
                targets = json.loads(r.read().decode("utf-8"))
            for t in targets:
                if t.get("type") == "page" and t.get("webSocketDebuggerUrl"):
                    return t["webSocketDebuggerUrl"]
        except Exception:
            time.sleep(0.05)
    raise RuntimeError("No debuggable page target found in headless Chrome")


def _collect_diagnostics(events):
    console_errors, console_warnings, page_errors, failed_requests = [], [], [], []
    for ev in events:
        m = ev.get("method")
        p = ev.get("params") or {}
        if m == "Runtime.consoleAPICalled":
            kind = p.get("type", "")
            parts = []
            for arg in p.get("args") or []:
                if "value" in arg:
                    parts.append(str(arg["value"]))
                elif "description" in arg:
                    parts.append(str(arg["description"]))
            text = " ".join(parts).strip()[:300]
            if kind == "error" and len(console_errors) < 20:
                console_errors.append(text)
            elif kind == "warning" and len(console_warnings) < 20:
                console_warnings.append(text)
        elif m == "Runtime.exceptionThrown" and len(page_errors) < 20:
            det = p.get("exceptionDetails") or {}
            exc = det.get("exception") or {}
            msg = exc.get("description") or det.get("text") or "Uncaught exception"
            page_errors.append(str(msg).splitlines()[0][:300])
        elif m == "Network.responseReceived" and len(failed_requests) < 20:
            resp = p.get("response") or {}
            status = int(resp.get("status") or 0)
            if status >= 400:
                failed_requests.append(f"{status} {resp.get('url', '')[:200]}")
        elif m == "Network.loadingFailed" and len(failed_requests) < 20:
            if not p.get("canceled"):
                failed_requests.append(f"FAILED ({p.get('errorText', 'load error')})")
    return console_errors, console_warnings, page_errors, failed_requests


def _is_loopback(host):
    host = (host or "").lower().strip("[]")
    return host in ("localhost", "127.0.0.1", "::1") or host.endswith(".localhost")


def _eval(cdp, expr, deadline, wait=False):
    res = cdp.call("Runtime.evaluate", {"expression": expr, "returnByValue": True, "awaitPromise": wait}, deadline=deadline)
    if res.get("exceptionDetails"):
        det = res["exceptionDetails"]
        raise RuntimeError(str((det.get("exception") or {}).get("description") or det.get("text") or "script failed").splitlines()[0][:300])
    return (res.get("result") or {}).get("value")


def _navigate(cdp, url, deadline):
    # A blank page first: the same URL with a #fragment would not reload.
    cdp.call("Page.navigate", {"url": "about:blank"}, deadline=deadline)
    cdp.pump(1.0, stop_event="Page.loadEventFired", deadline=deadline)
    cdp.events.clear()
    nav = cdp.call("Page.navigate", {"url": url}, deadline=deadline)
    if nav.get("errorText"):
        raise RuntimeError(f"Navigation failed: {nav['errorText']}")
    cdp.pump(max(1.0, min(8.0, deadline - time.monotonic() - 1.0)), stop_event="Page.loadEventFired", deadline=deadline)


def _stay_local(cdp, deadline):
    host = _eval(cdp, "location.hostname", deadline)
    if not _is_loopback(host):
        raise RuntimeError(f"the page left the local site for {host}; web_qa only inspects local pages")


def _interact(cdp, clicks, hover, deadline):
    """Click each selector in order, then rest the pointer on `hover`."""
    for sel in clicks:
        found = _eval(cdp, f"(() => {{ const el = document.querySelector({json.dumps(sel)}); if (!el) return false; el.scrollIntoView({{ block: 'center', behavior: 'instant' }}); el.click(); return true; }})()", deadline)
        if not found:
            raise RuntimeError(f"click: no element matches {sel}")
        cdp.pump(0.25, deadline=deadline)
        _stay_local(cdp, deadline)
    if hover:
        at = _eval(cdp, f"(() => {{ const el = document.querySelector({json.dumps(hover)}); if (!el) return null; el.scrollIntoView({{ block: 'nearest', behavior: 'instant' }}); const r = el.getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; }})()", deadline)
        if not at:
            raise RuntimeError(f"hover: no element matches {hover}")
        cdp.call("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": at[0], "y": at[1]}, deadline=deadline)
        cdp.pump(0.25, deadline=deadline)


def _rendered_fonts(cdp, selectors, deadline):
    """Where the family on screen is not the one the CSS asked for."""
    out, seen = [], set()
    root = cdp.call("DOM.getDocument", {"depth": 0}, deadline=deadline)["root"]["nodeId"]
    for sel in [*_FONT_PROBES, *selectors[:4]]:
        try:
            node = cdp.call("DOM.querySelector", {"nodeId": root, "selector": sel}, deadline=deadline).get("nodeId")
            if not node:
                continue
            fonts = cdp.call("CSS.getPlatformFontsForNode", {"nodeId": node}, deadline=deadline).get("fonts") or []
            asked = _eval(cdp, f"getComputedStyle(document.querySelector({json.dumps(sel)})).fontFamily", deadline) or ""
        except RuntimeError:
            continue  # an invalid selector is reported by the audit
        first = asked.split(",")[0].strip().strip("\"'")
        if not fonts or not first or first.lower() in _SYSTEM_FONTS or first.lower().startswith("ui-"):
            continue
        used = max(fonts, key=lambda f: f.get("glyphCount", 0))
        name = used.get("familyName", "")
        same = first.lower() in name.lower() or name.lower() in first.lower()
        if used.get("isCustomFont") or same or (first, name) in seen:
            continue
        seen.add((first, name))
        out.append(f'{sel} asks for "{first}" but renders in {name}')
    return out


def _capture(cdp, shot_dir, stem, w, full_page, deadline):
    """One shot of the fold, or the whole page in readable parts.

    A long page in one image is scaled down until its text is unreadable, so a
    full-page capture is cut into at most MAX_PARTS stacked images.
    """
    clips, page_h, covered = [None], 0, 0
    if full_page:
        size = cdp.call("Page.getLayoutMetrics", deadline=deadline).get("cssContentSize") or {}
        page_h, page_w = int(size.get("height") or 0), int(size.get("width") or w)
        base = int(page_w * 1.25) if page_w > PHONE_MAX_WIDTH else 1200
        part = max(base, min(2 * base, -(-page_h // MAX_PARTS)))
        if page_h > base * 1.15:
            clips = [{"x": 0, "y": y, "width": page_w, "height": min(part, page_h - y), "scale": 1} for y in range(0, page_h, part)][:MAX_PARTS]
            covered = int(clips[-1]["y"] + clips[-1]["height"])
        else:
            covered = page_h
    paths = []
    for i, clip in enumerate(clips):
        params = {"format": "png", "captureBeyondViewport": full_page}
        if clip:
            params["clip"] = clip
        data = cdp.call("Page.captureScreenshot", params, deadline=deadline).get("data") or ""
        if data:
            out_file = shot_dir / f"{stem}_{i + 1}.png"
            out_file.write_bytes(base64.b64decode(data))
            paths.append(str(out_file))
    return paths, page_h, covered


def run(cfg):
    chrome = find_chrome()
    if not chrome:
        return {
            "ok": False,
            "error": "No Chromium/Chrome executable found. Install Chrome or Chromium, or set GRAFF_CHROME to its binary path.",
        }
    timeout_s = max(3.0, min(float(cfg.get("timeout_ms", 20000)) / 1000.0, 60.0))
    deadline = time.monotonic() + timeout_s
    wait_s = max(0.0, min(float(cfg.get("wait_ms", 500)) / 1000.0, 15.0))
    viewports = cfg.get("viewports") or [[1440, 900]]
    selectors = cfg.get("selectors") or []
    full_page = bool(cfg.get("full_page", False))
    take_shot = bool(cfg.get("screenshot", True))
    shot_dir = Path(cfg["shot_dir"])
    clicks = cfg.get("click") or []
    hover = cfg.get("hover") or ""
    scheme = "dark" if cfg.get("color_scheme") == "dark" else "light"

    httpd = None
    proc = None
    cdp = None
    user_dir = cfg.get("profile_dir") or tempfile.mkdtemp(prefix="graff-webqa-profile-")
    try:
        if cfg.get("target_kind") == "file":
            httpd, nav_url = start_local_server(Path(cfg["target"]))
        else:
            nav_url = cfg["target"]
            u = urllib.parse.urlsplit(nav_url)
            if u.scheme not in ("http", "https") or not _is_loopback(u.hostname):
                return {"ok": False, "error": "web_qa only inspects loopback URLs or local workspace HTML files."}

        proc, port, sandboxed = _launch_chrome(chrome, user_dir, deadline)
        ws_url = _pick_page_ws(port, deadline)
        cdp = CdpClient(ws_url, deadline)
        cdp.call("Page.enable", deadline=deadline)
        cdp.call("Runtime.enable", deadline=deadline)
        cdp.call("Network.enable", deadline=deadline)

        cdp.call("DOM.enable", deadline=deadline)
        cdp.call("CSS.enable", deadline=deadline)
        # Pinned, so a run does not follow the machine's own light/dark setting.
        cdp.call("Emulation.setEmulatedMedia", {"features": [{"name": "prefers-color-scheme", "value": scheme}]}, deadline=deadline)

        results = []
        reported = set()
        for idx, vp in enumerate(viewports):
            w, h = int(vp[0]), int(vp[1])
            phone = w <= PHONE_MAX_WIDTH
            cdp.call("Emulation.setDeviceMetricsOverride", {
                "width": w, "height": h, "deviceScaleFactor": 2 if phone and not full_page else 1, "mobile": phone,
            }, deadline=deadline)
            cdp.call("Emulation.setTouchEmulationEnabled", {"enabled": phone, "maxTouchPoints": 5 if phone else 1}, deadline=deadline)
            # Loaded afresh at each size: a page that measures itself on load,
            # or was left open by a click, would otherwise show a stale state.
            _navigate(cdp, nav_url, deadline)
            if wait_s > 0:
                cdp.pump(wait_s, deadline=deadline)
            _stay_local(cdp, deadline)
            if full_page:
                _eval(cdp, _SCROLL_JS, deadline, wait=True)
            _interact(cdp, clicks, "" if phone else hover, deadline)  # a phone has no hover
            _eval(cdp, _SETTLE_JS, deadline, wait=True)

            opts = json.dumps({"selectors": selectors, "touch": phone})
            audit = _eval(cdp, f"({cfg['audit_js']})({opts})", deadline) or {}
            audit["fontFallbacks"] = _rendered_fonts(cdp, selectors, deadline)
            shots, page_h, covered = _capture(cdp, shot_dir, f"vp_{idx}_{w}x{h}", w, full_page, deadline) if take_shot else ([], 0, 0)

            # The same page loads once per size; say each problem once.
            fresh = []
            for group in _collect_diagnostics(cdp.events):
                fresh.append([x for x in dict.fromkeys(group) if x not in reported])
                reported.update(group)
            results.append({
                "viewport": f"{w}x{h}",
                "phone": phone,
                "colorScheme": scheme,
                "audit": audit,
                "consoleErrors": fresh[0],
                "consoleWarnings": fresh[1],
                "pageErrors": fresh[2],
                "failedRequests": fresh[3],
                "screenshots": shots,
                "pageHeight": page_h,
                "capturedHeight": covered,
            })

        return {"ok": True, "sandboxed": sandboxed, "viewports": results}
    except Exception as exc:
        return {"ok": False, "error": str(exc)}
    finally:
        if cdp is not None:
            cdp.close()
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=2)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
        if httpd is not None:
            httpd.shutdown()
            httpd.server_close()
        shutil.rmtree(user_dir, ignore_errors=True)


def main():
    try:
        cfg = json.loads(sys.stdin.read())
        out = run(cfg)
    except Exception as exc:
        out = {"ok": False, "error": f"web_qa driver error: {exc}"}
    sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")
    sys.stdout.flush()


if __name__ == "__main__":
    main()
