#!/usr/bin/env bash
# Offline check for install.sh --fire-only: verifies SHA256SUMS, preserves
# .fire-build/, installs fire/firec symlinks atomically, detects current
# versions, rejects tampered archives, and honors HARNESS_NO_FIRE=1.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALLER="$ROOT/install.sh"
tmp="$(mktemp -d)"
srv_pid=""
trap 'if [ -n "$srv_pid" ]; then kill "$srv_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

os="$(uname -s)"; arch="$(uname -m)"
case "$os" in Darwin) fp="macos" ;; Linux) fp="linux" ;; *) echo "skip: unsupported OS"; exit 0 ;; esac
case "$arch" in arm64|aarch64) fp="$fp-arm64" ;; x86_64|amd64) fp="$fp-x64" ;; *) echo "skip: unsupported arch"; exit 0 ;; esac

ver="9.9.9"
kit_name="fire-$ver-$fp"
dist="$tmp/dist"
pkg="$tmp/build/$kit_name"
mkdir -p "$dist" "$pkg/.fire-build"
printf '%s\n' "$ver" > "$pkg/VERSION"
printf '#!/bin/sh\necho "fire %s"\n' "$ver" > "$pkg/fire"
printf '#!/bin/sh\necho "firec %s"\n' "$ver" > "$pkg/.fire-build/firec"
ln -s .fire-build/firec "$pkg/firec"
chmod 0755 "$pkg/fire" "$pkg/.fire-build/firec"
tar -czf "$dist/$kit_name.tar.gz" -C "$tmp/build" "$kit_name"
if command -v sha256sum >/dev/null 2>&1; then
  hash="$(sha256sum < "$dist/$kit_name.tar.gz" | awk '{print $1}')"
else
  hash="$(shasum -a 256 < "$dist/$kit_name.tar.gz" | awk '{print $1}')"
fi
printf '%s  %s.tar.gz\n' "$hash" "$kit_name" > "$dist/SHA256SUMS"

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$dist" >/dev/null 2>&1 &
srv_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  curl -fsS "http://127.0.0.1:$port/SHA256SUMS" >/dev/null 2>&1 && break
  sleep 0.1
done

prefix="$tmp/prefix"
mkdir -p "$prefix/bin"

# Opt-out.
out="$(HARNESS_DIR="$prefix/bin" HARNESS_NO_FIRE=1 FIRE_VERSION="$ver" FIRE_DIST_URL="http://127.0.0.1:$port" bash "$INSTALLER" --fire-only)"
[ "$out" = "skipped" ] || fail "expected skipped, got: $out"
[ ! -e "$prefix/bin/fire" ] || fail "HARNESS_NO_FIRE still installed fire"

# Fresh install.
out="$(HARNESS_DIR="$prefix/bin" FIRE_VERSION="$ver" FIRE_DIST_URL="http://127.0.0.1:$port" bash "$INSTALLER" --fire-only)"
[ "$out" = "installed $ver" ] || fail "expected installed $ver, got: $out"
[ "$("$prefix/bin/fire" --version)" = "fire $ver" ] || fail "fire --version mismatch"
[ -x "$prefix/lib/fire-$ver/.fire-build/firec" ] || fail ".fire-build/firec missing"
[ -L "$prefix/bin/firec" ] || fail "firec symlink missing"

# Idempotent current check.
out="$(HARNESS_DIR="$prefix/bin" FIRE_VERSION="$ver" FIRE_DIST_URL="http://127.0.0.1:$port" bash "$INSTALLER" --fire-only)"
[ "$out" = "current" ] || fail "expected current, got: $out"

# --companions-only honors HARNESS_NO_SUITE=1 while still updating fire.
prefix_comp="$tmp/prefix-comp"
mkdir -p "$prefix_comp/bin"
out="$(HARNESS_DIR="$prefix_comp/bin" HARNESS_NO_SUITE=1 HARNESS_NO_CODEDB=1 FIRE_VERSION="$ver" FIRE_DIST_URL="http://127.0.0.1:$port" bash "$INSTALLER" --companions-only)"
printf '%s\n' "$out" | grep -q 'fire' || fail "expected fire status in companions-only, got: $out"
[ -x "$prefix_comp/bin/fire" ] || fail "companions-only with HARNESS_NO_SUITE=1 did not install fire"
out="$(HARNESS_DIR="$prefix_comp/bin" HARNESS_NO_SUITE=1 HARNESS_NO_CODEDB=1 FIRE_VERSION="$ver" FIRE_DIST_URL="http://127.0.0.1:$port" bash "$INSTALLER" --companions-only)"
printf '%s\n' "$out" | grep -q 'up to date' || fail "expected up to date on rerun, got: $out"

# --companions-only honors HARNESS_NO_GRAFF=1 opt-out.
prefix_off="$tmp/prefix-off"
mkdir -p "$prefix_off/bin"
out="$(HARNESS_DIR="$prefix_off/bin" HARNESS_NO_GRAFF=1 FIRE_VERSION="$ver" FIRE_DIST_URL="http://127.0.0.1:$port" bash "$INSTALLER" --companions-only)"
[ -z "$out" ] || fail "expected empty output with HARNESS_NO_GRAFF=1, got: $out"
[ ! -e "$prefix_off/bin/fire" ] || fail "HARNESS_NO_GRAFF=1 still installed fire"

# Tampered SHA256SUMS is rejected without clobbering existing install.
printf '%064d  %s.tar.gz\n' 0 "$kit_name" > "$dist/SHA256SUMS"
prefix2="$tmp/prefix2"
mkdir -p "$prefix2/bin"
out="$(HARNESS_DIR="$prefix2/bin" FIRE_VERSION="$ver" FIRE_DIST_URL="http://127.0.0.1:$port" bash "$INSTALLER" --fire-only)"
[ "$out" = "failed" ] || fail "expected failed on tampered SHA256SUMS, got: $out"
[ ! -e "$prefix2/bin/fire" ] || fail "tampered install created fire"

printf 'ok\n'
