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

_AUDIT_JS = r"""((selectors) => {
  const selOf = (el) => {
    if (!el || !el.tagName) return "";
    let s = el.tagName.toLowerCase();
    if (el.id) return s + "#" + el.id;
    const cls = typeof el.className === "string" ? el.className.trim().split(/\s+/).filter(Boolean).slice(0, 2) : [];
    if (cls.length) s += "." + cls.join(".");
    return s;
  };
  const iw = window.innerWidth || document.documentElement.clientWidth || 0;
  const ih = window.innerHeight || document.documentElement.clientHeight || 0;
  const sw = Math.max(document.documentElement.scrollWidth || 0, document.body ? document.body.scrollWidth : 0);
  const sh = Math.max(document.documentElement.scrollHeight || 0, document.body ? document.body.scrollHeight : 0);
  const overflowOffenders = [];
  if (sw > iw + 1) {
    for (const el of document.querySelectorAll("body *")) {
      const r = el.getBoundingClientRect();
      if (r.width > 0 && r.height > 0 && r.right > iw + 1) {
        overflowOffenders.push({
          selector: selOf(el),
          right: Math.round(r.right),
          width: Math.round(r.width),
          overflowPx: Math.round(r.right - iw),
        });
        if (overflowOffenders.length >= 6) break;
      }
    }
  }
  const brokenImages = [];
  let missingAlt = 0;
  for (const img of document.querySelectorAll("img")) {
    if (img.complete && img.naturalWidth === 0) {
      if (brokenImages.length < 10) brokenImages.push(img.getAttribute("src") || "(no src)");
    }
    if (!img.hasAttribute("alt")) missingAlt++;
  }
  const unlabeledInteractive = [];
  for (const el of document.querySelectorAll("button, a[href], input:not([type=hidden]), select, textarea")) {
    const r = el.getBoundingClientRect();
    if (r.width === 0 && r.height === 0) continue;
    const label = (el.getAttribute("aria-label") || el.getAttribute("title") || el.getAttribute("placeholder") || el.innerText || "").trim();
    if (!label && !el.getAttribute("aria-labelledby")) {
      unlabeledInteractive.push(selOf(el));
      if (unlabeledInteractive.length >= 10) break;
    }
  }
  const headings = [];
  for (const h of document.querySelectorAll("h1,h2,h3,h4,h5,h6")) {
    headings.push({ tag: h.tagName.toLowerCase(), text: (h.innerText || "").trim().slice(0, 60) });
    if (headings.length >= 12) break;
  }
  const selectorStyles = [];
  for (const q of (selectors || [])) {
    try {
      const matches = document.querySelectorAll(q);
      if (!matches.length) {
        selectorStyles.push({ selector: q, count: 0 });
        continue;
      }
      const el = matches[0];
      const cs = getComputedStyle(el);
      const r = el.getBoundingClientRect();
      selectorStyles.push({
        selector: q,
        count: matches.length,
        tag: el.tagName.toLowerCase(),
        text: (el.innerText || "").trim().replace(/\s+/g, " ").slice(0, 80),
        visible: cs.display !== "none" && cs.visibility !== "hidden" && parseFloat(cs.opacity || "1") > 0 && r.width > 0 && r.height > 0,
        rect: { x: Math.round(r.x), y: Math.round(r.y), w: Math.round(r.width), h: Math.round(r.height) },
        styles: {
          display: cs.display, position: cs.position, fontFamily: cs.fontFamily,
          fontSize: cs.fontSize, fontWeight: cs.fontWeight, lineHeight: cs.lineHeight,
          color: cs.color, backgroundColor: cs.backgroundColor,
          padding: cs.padding, margin: cs.margin, borderRadius: cs.borderRadius, opacity: cs.opacity,
        },
      });
    } catch (err) {
      selectorStyles.push({ selector: q, error: String(err) });
    }
  }
  return {
    title: document.title || "",
    url: location.href,
    innerWidth: iw, innerHeight: ih, scrollWidth: sw, scrollHeight: sh,
    overflowX: sw > iw + 1,
    overflowOffenders,
    brokenImages,
    missingAlt,
    unlabeledInteractive,
    headings,
    selectorStyles,
  };
})"""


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
    for name in ("google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "msedge", "brave-browser"):
        found = shutil.which(name)
        if found:
            return found
    home = Path.home()
    patterns = [
        str(home / "Library/Caches/ms-playwright/chromium-*/chrome-mac*/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"),
        str(home / "Library/Caches/ms-playwright/chromium-*/chrome-mac*/Chromium.app/Contents/MacOS/Chromium"),
        str(home / ".cache/ms-playwright/chromium-*/chrome-linux/chrome"),
    ]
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
            resp = self._recv_message(deadline)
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


def _launch_chrome(chrome_bin: str, user_dir: str, deadline: float):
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
            "--remote-debugging-port=0",
            f"--user-data-dir={user_dir}",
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
            if len(err_lines) < 20:
                err_lines.append(line)
            m = re.search(r"DevTools listening on ws://[^:/]+:(\d+)/", line)
            if m and port_holder[0] is None:
                port_holder[0] = int(m.group(1))

    t = threading.Thread(target=_reader, daemon=True)
    t.start()
    while port_holder[0] is None:
        if proc.poll() is not None:
            t.join(timeout=0.5)
            raise RuntimeError("Headless Chrome exited early: " + " | ".join(err_lines[-4:]))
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

    httpd = None
    proc = None
    cdp = None
    user_dir = tempfile.mkdtemp(prefix="graff-webqa-profile-")
    try:
        if cfg.get("target_kind") == "file":
            httpd, nav_url = start_local_server(Path(cfg["target"]))
        else:
            nav_url = cfg["target"]
            u = urllib.parse.urlsplit(nav_url)
            host = (u.hostname or "").lower()
            if u.scheme not in ("http", "https") or not (host in ("localhost", "127.0.0.1", "::1") or host.endswith(".localhost")):
                return {"ok": False, "error": "web_qa only inspects loopback URLs or local workspace HTML files."}

        proc, port = _launch_chrome(chrome, user_dir, deadline)
        ws_url = _pick_page_ws(port, deadline)
        cdp = CdpClient(ws_url, deadline)
        cdp.call("Page.enable", deadline=deadline)
        cdp.call("Runtime.enable", deadline=deadline)
        cdp.call("Network.enable", deadline=deadline)

        results = []
        for idx, vp in enumerate(viewports):
            w, h = int(vp[0]), int(vp[1])
            cdp.events.clear()
            cdp.call("Emulation.setDeviceMetricsOverride", {
                "width": w, "height": h, "deviceScaleFactor": 1, "mobile": False,
            }, deadline=deadline)
            if idx == 0:
                nav = cdp.call("Page.navigate", {"url": nav_url}, deadline=deadline)
                if nav.get("errorText"):
                    return {"ok": False, "error": f"Navigation failed: {nav['errorText']}"}
                cdp.pump(max(1.0, min(8.0, deadline - time.monotonic() - 1.0)), stop_event="Page.loadEventFired", deadline=deadline)
                if wait_s > 0:
                    cdp.pump(wait_s, deadline=deadline)
            else:
                cdp.pump(min(wait_s, 0.35), deadline=deadline)

            ev_expr = f"({_AUDIT_JS})({json.dumps(selectors)})"
            eval_res = cdp.call("Runtime.evaluate", {"expression": ev_expr, "returnByValue": True}, deadline=deadline)
            audit = (eval_res.get("result") or {}).get("value") or {}
            c_err, c_warn, p_err, net_err = _collect_diagnostics(cdp.events)

            shot_path = None
            if take_shot:
                shot_res = cdp.call("Page.captureScreenshot", {
                    "format": "png", "captureBeyondViewport": full_page,
                }, deadline=deadline)
                b64_png = shot_res.get("data") or ""
                if b64_png:
                    out_file = shot_dir / f"vp_{idx}_{w}x{h}.png"
                    out_file.write_bytes(base64.b64decode(b64_png))
                    shot_path = str(out_file)

            results.append({
                "viewport": f"{w}x{h}",
                "audit": audit,
                "consoleErrors": c_err,
                "consoleWarnings": c_warn,
                "pageErrors": p_err,
                "failedRequests": net_err,
                "screenshot": shot_path,
            })

        return {"ok": True, "viewports": results}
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
