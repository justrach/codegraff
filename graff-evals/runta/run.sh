#!/bin/sh
# Runta copies the Gist as plain text. Use sh for both entry points.
set -eu
URL=https://github.com/justrach/codegraff/releases/download/runta-0.302.74.115-4/graff-x86_64-linux
SHA256=35192ceece19313116cd53345008ebf6199fba7cc8bfd87db83d3a76d4d6f235
VERSION=v0.302.74.115-runta.4
ROOT=$(dirname "$0")
OUT=/tmp/codegraff-arena

fail() {
    printf '%s: %s\n' "$1" "$2" >&2
    if [ -n "${RUNTA_ERROR_PATH:-}" ]; then
        printf '%s: %s\n' "$1" "$2" >"$RUNTA_ERROR_PATH"
    fi
    exit "${3:-1}"
}

install_fail() { fail HarnessInstallError "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

collector_ready() {
    # Runta executes the artifact collector inside the task image.
    python3 -I -S -c 'import glob, json, shutil, sys, zipfile; from pathlib import Path' 2>/dev/null
}

prepare_image() {
    set --
    have curl || have wget || set -- "$@" curl
    [ -s /etc/ssl/certs/ca-certificates.crt ] || [ -s /etc/ssl/cert.pem ] ||
        [ -s /etc/pki/tls/certs/ca-bundle.crt ] || [ -s "${SSL_CERT_FILE:-}" ] ||
        set -- "$@" ca-certificates
    collector_ready || set -- "$@" python3
    [ "$#" -gt 0 ] || return 0
    if have apt-get; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o Acquire::Retries=2 -qq update ||
            install_fail "apt-get update failed (exit $?)"
        apt-get -o Acquire::Retries=2 -qq install -y --no-install-recommends "$@" ||
            install_fail "apt-get could not install $* (exit $?)"
    elif have apk; then
        apk add --no-cache "$@" ||
            install_fail "apk could not install $* (exit $?)"
    else
        install_fail "Missing $* and no supported package manager"
    fi
    collector_ready || install_fail "Runta output collection needs python3 with its standard library"
}

# The idle and handoff checks use lsof to distinguish a listening service
# from a finite job. Keep a restricted image usable if this helper is absent.
prepare_listener_check() {
    have lsof && return 0
    if have apt-get; then
        export DEBIAN_FRONTEND=noninteractive
        if ! apt-cache show lsof >/dev/null 2>&1; then
            apt-get -qq -o Acquire::Retries=0 -o Acquire::http::Timeout=8 update || return 1
        fi
        apt-get -qq -o Acquire::Retries=0 -o Acquire::http::Timeout=8 install -y --no-install-recommends lsof || return 1
    elif have apk; then
        apk add --no-cache lsof || return 1
    fi
    have lsof
}

install_graff() {
    unset RUNTA_MODEL_API_KEY
    [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] ||
        install_fail "The pinned build requires Linux x86-64"
    prepare_image
    prepare_listener_check || printf '%s\n' 'Optional lsof unavailable, some services may delay completion.' >&2
    mkdir -p "$ROOT/bin" || install_fail "Cannot create the bundle bin directory"
    tmp=$ROOT/bin/graff.download.$$
    trap 'rm -f "$tmp"' EXIT
    if have curl; then
        curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 15 \
            --max-time 90 -o "$tmp" "$URL" ||
            install_fail "curl could not fetch Graff from GitHub Releases (exit $?)"
    else
        wget -T 90 -O "$tmp" "$URL" ||
            install_fail "wget could not fetch Graff from GitHub Releases (exit $?)"
    fi
    if have sha256sum; then
        digest=$(sha256sum "$tmp") || install_fail "sha256sum failed (exit $?)"
    elif have shasum; then
        digest=$(shasum -a 256 "$tmp") || install_fail "shasum failed (exit $?)"
    else
        install_fail "Need sha256sum or shasum to verify Graff"
    fi
    [ "${digest%% *}" = "$SHA256" ] || install_fail "Graff SHA-256 checksum mismatch"
    chmod 755 "$tmp" || install_fail "Cannot mark Graff executable"
    version=$("$tmp" --version) || install_fail "Graff version check failed (exit $?)"
    [ "$version" = "graff $VERSION" ] || install_fail "Unexpected Graff version"
    mv -f "$tmp" "$ROOT/bin/graff" || install_fail "Cannot install Graff into the bundle"
    trap - EXIT
    printf '%s\n' "$version"
}

if [ "$#" = 1 ] && [ "$1" = --install ]; then
    install_graff
    exit 0
fi

setup_fail() { fail HarnessSetupError "$1"; }
[ "$#" = 3 ] || setup_fail "Expected a task path, model and reasoning effort"
task=$1
model=$2
effort=$3
base=${RUNTA_MODEL_BASE_URL:-}
[ -n "$base" ] && [ -n "${RUNTA_MODEL_API_KEY:-}" ] || setup_fail "Set a model provider in Runta"
lowercase() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
case $(lowercase "${RUNTA_MODEL_API_FORMAT:-}") in
    *anthropic*|*responses*|*messages*) setup_fail "Choose a Chat Completions endpoint" ;;
esac
while [ "${base%/}" != "$base" ]; do base=${base%/}; done
base=${base%/chat/completions}
# Only interpolate URL and model strings that can be represented literally in JSON.
case "$base" in
    *[!A-Za-z0-9./:_~%+-]*|*:///*) setup_fail "Use a base URL without credentials or query parameters" ;;
    http://?*|https://?*) ;;
    *) setup_fail "Invalid provider base URL" ;;
esac
case "${base#*://}" in
    api.moonshot.ai|api.moonshot.cn|api.kimi.com) base=$base/v1 ;;
esac
case "$model" in *[!A-Za-z0-9./:_+-]*) setup_fail "Invalid model ID" ;; esac
case $(lowercase "${model##*/}") in
    kimi-k3|glm-5.3-flash) ;;
    deepseek-flash|deepseek-v4-flash|deepseek-v4-pro) ;;
    deepseek-v4.1-flash-1017|deepseek-v4.1-flash-1214) ;;
    *) setup_fail "Unsupported model for this contract" ;;
esac
case "$effort" in low|high|max) ;; *) setup_fail "Invalid reasoning effort" ;; esac
[ -f "$task" ] && [ -s "$task" ] && [ -r "$task" ] || setup_fail "Missing or empty problem statement"

umask 077
mkdir "$OUT" || setup_fail "Cannot create a fresh output directory"
export GRAFF_ROUTER_CONFIG="$OUT/router.json" GRAFF_MCP_CONFIG="$OUT/mcp.json"
export GRAFF_ATIF_PATH="$OUT/trajectory.json" GRAFF_REASONING_EFFORT="$effort"
cat >"$GRAFF_ROUTER_CONFIG" <<JSON
{
  "id":"runta", "base_url":"$base", "env_key":"RUNTA_MODEL_API_KEY",
  "default_model":"$model", "context_window":1048576, "max_output_tokens":131072,
  "raw_reasoning_limit_bytes":524288,
  "takes_effort":true, "reasoning_effort_only":true
}
JSON
printf '%s\n' '{"mcpServers":{}}' >"$GRAFF_MCP_CONFIG"
export GRAFF_NO_PLUGINS=1 GRAFF_NO_TELEMETRY=1 GRAFF_NO_UPDATE_CHECK=1
export GRAFF_BEHAVIOR_UPLOAD=off GRAFF_BEHAVIOR_TRACE=off GRAFF_FLEET=off
export GRAFF_HOSTED_COMPACT=0 GRAFF_LEARN_AUTO=off NO_COLOR=1
export GRAFF_WAIT_ON_YIELD=1
unset GRAFF_TOOL_ENV_PASS

# The sandbox may provide a CA bundle outside Zig's system search paths.
# The warmed HTTP/1.1 client loads it on startup and after a client rotation.
unset GRAFF_EXTRA_CA_CERTS
case "${SSL_CERT_FILE:-}" in
    /*)
        [ -f "$SSL_CERT_FILE" ] && [ -s "$SSL_CERT_FILE" ] && [ -r "$SSL_CERT_FILE" ] ||
            setup_fail "Runtime CA bundle is missing, empty or unreadable"
        export GRAFF_EXTRA_CA_CERTS="$SSL_CERT_FILE" GRAFF_HTTP2=off
        ;;
    "") ;;
    *) setup_fail "Runtime CA bundle must have an absolute path" ;;
esac

# Export fixed labels only, never provider text, paths, or command output.
read_failure() {
    reason="transient failure"
    progress=""
    reported=no
    while IFS= read -r line; do
        case "$line" in
            "note: "*" tool call(s) completed before the failure"*) progress=", tools already ran" ;;
            "turn failed (transient_failure): "*)
                reported=yes
                case "$line" in
                    *"server error (5xx)"*|*"HTTP 5"[0-9][0-9]*|*ServerError*) reason="provider server error (5xx)" ;;
                    *status=429*|*"HTTP 429"*) reason="provider rate limited (429)" ;;
                    *rate_limit*|*RateLimited*|*"rate limited"*) reason="provider rate limited" ;;
                    *overloaded*|*"temporarily unavailable"*) reason="provider unavailable" ;;
                    *UnknownHostName*|*NameServer*|*HostNameResolution*) reason="DNS failure" ;;
                    *CaWarmFailed*|*CertificateBundle*) reason="TLS CA bundle load failed" ;;
                    *Tls*|*Certificate*) reason="TLS connection failed" ;;
                    *StreamStalled*|*"stream stalled"*) reason="stream stalled" ;;
                    *StreamDropped*|*StreamInterrupted*|*StreamReadFailed*|*"stream dropped"*) reason="stream dropped" ;;
                    *EmptyCompletion*|*"empty reply"*) reason="empty reply" ;;
                    *HungRequest*|*TimedOut*|*"timed out"*|*timeout*) reason="request timeout" ;;
                    *ConnectionRefused*) reason="connection refused" ;;
                    *ConnectionResetByPeer*) reason="connection reset" ;;
                    *"network error:"*) reason="network failure" ;;
                    *) reason="transient failure" ;;
                esac
                ;;
        esac
    done <"$log"
}

# The CLI has already retried the request. Allow one fresh process only
# if both the event stream and the native trajectory prove no task progress.
recovery_delay() {
    [ "$move_state" = yes ] && [ "$reported" = yes ] && [ -z "$progress" ] || return 1
    [ -f "$events" ] && [ ! -L "$events" ] || return 1
    [ -f "$GRAFF_ATIF_PATH" ] && [ ! -L "$GRAFF_ATIF_PATH" ] || return 1
    python3 -I -S - "$events" "$GRAFF_ATIF_PATH" 2>/dev/null <<'PY'
import json, random, sys

def eligible():
    with open(sys.argv[1], "rb") as stream:
        for expected in ("run_started", "model_call_started", "model_call_finished", "result"):
            event = json.loads(stream.readline())
            if event["type"] != expected:
                return False
            if expected == "model_call_finished" and (event["ok"] is not False or event["retried"] is not False):
                return False
        if stream.read(1):
            return False
    usage = event["usage"]
    if not (event["status"] == "failed" and event["reason"] == "transient_failure"
            and event["retryable"] is True and event["exit_code"] == 75
            and event["turns"] == event["model_calls"] == 1
            and usage["api_calls"] == 0 and usage["failed_attempts_without_usage"] > 0):
        return False
    with open(sys.argv[2], "rb") as f:
        trace = json.load(f)
    step, = trace["steps"]
    return (trace["trajectory_id"] == "root" and not trace.get("subagent_trajectories")
            and set(step) == {"step_id", "source", "message"}
            and step["step_id"] == 1 and step["source"] == "user")

if not eligible():
    sys.exit(1)
# Wait at least the CLI's Retry-After cap and stagger parallel starts.
print(random.randint(30, 40))
PY
}

# Never copy free-form strings out of the working logs. An interrupted
# process may leave a partial line or no result event at all.
diagnose() {
    python3 -I -S - "$OUT" "$status" "$VERSION" 2>/dev/null <<'PY'
import json, os, re, stat, sys

out, code, version = sys.argv[1:]
code = int(code)
report = dict(version=version, exit_code=code, reason="unknown", signal_sender=None,
              calls_started=0, calls_finished=0, calls_failed=0, calls_retried=0,
              tools_started=0, tools_finished=0, tool_errors=0, yield_calls=0, duration_ms=None,
              last_guard=None, guard_stops=0, result_seen=False, partial_log=False)

def lines(name):
    # Bound memory even for a large tool payload or an incomplete final event.
    try:
        fd = os.open(os.path.join(out, name), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as f:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                report["partial_log"] = True
                return
            while True:
                raw = f.readline(1024 * 1024)
                if not raw:
                    return
                if not raw.endswith(b"\n"):
                    report["partial_log"] = True
                    while raw and not raw.endswith(b"\n"):
                        raw = f.readline(1024 * 1024)
                    continue
                yield raw.rstrip(b"\r\n")
    except OSError:
        report["partial_log"] = True

reasons = {
    0: ("completed",), 1: ("failed", "session_save_failed"),
    2: ("unfinished_work", "model_loop", "output_length_exhausted"),
    3: ("budget_exhausted",), 4: ("quota_exhausted",), 75: ("transient_failure",),
    77: ("authentication_required",), 78: ("invalid_request",), 130: ("cancelled",),
}
for line in lines("graff.jsonl"):
    try:
        event = json.loads(line)
    except (ValueError, RecursionError):
        report["partial_log"] = True
        continue
    if not isinstance(event, dict):
        continue
    kind = event.get("type")
    if kind == "model_call_started":
        report["calls_started"] += 1
    elif kind == "model_call_finished":
        report["calls_finished"] += 1
        report["calls_failed"] += event.get("ok") is False
        report["calls_retried"] += event.get("retried") is True
    elif kind == "tool_call_started":
        report["tools_started"] += 1
        report["yield_calls"] += event.get("name") == "yield_turn"
    elif kind == "tool_call_finished":
        report["tools_finished"] += 1
        report["tool_errors"] += event.get("is_error") is True
    elif kind == "result" and event.get("exit_code") == code:
        report["result_seen"] = True
        if event.get("reason") in reasons.get(code, ()):
            report["reason"] = event["reason"]
        ms = event.get("duration_ms")
        if type(ms) is int and 0 <= ms < 2**53:
            report["duration_ms"] = ms

if code == 143:
    report.update(reason="sigterm", signal_sender="unknown")
for line in lines("graff.stderr"):
    guard = re.fullmatch(rb"graff: stream guard (raw_reasoning_limit|summary_limit|visible_text_limit|repetitive_reasoning|repetitive_text)", line)
    if guard:
        report["guard_stops"] += 1
        report["last_guard"] = guard[1].decode()
    if code == 143:
        sender = re.fullmatch(rb"graff: stopped by SIGTERM from pid [0-9]+ \((pkill|killall|kill|timeout|sh|bash|dash|python3|python|graff|init|tini)\)", line)
        if sender:
            report["signal_sender"] = sender[1].decode()
        elif re.fullmatch(rb"graff: stopped by SIGTERM from pid [0-9]+ \(python3\.[0-9]{1,2}\)", line):
            report["signal_sender"] = "python3"

with open(os.path.join(out, "diagnostics.json"), "x") as f:
    json.dump(report, f, sort_keys=True)
    f.write("\n")
detail = report["reason"]
if code == 143:
    detail = "SIGTERM, sender " + report["signal_sender"]
elif code == 2 and report["last_guard"]:
    detail += ", last guard " + report["last_guard"]
print("%s, %d tools finished" % (detail, report["tools_finished"]))
PY
}

move_state=yes
if [ -e .graff ] || [ -L .graff ]; then move_state=no; fi
log=$OUT/graff.stderr
events=$OUT/graff.jsonl
trap 'rm -f "$log" "$events"' EXIT
run_graff() {
    status=0
    "$ROOT/bin/graff" --json --no-resume --no-subagent-tier --no-orchestrator --no-telemetry \
        --learning-privacy local --model "runta/$model" \
        --append-system-prompt "Manage services by their exact process IDs. Avoid broad name or command-line matches. Leave services running only when the task requires it. For background builds or downloads, use shell action=output with a positive wait_ms or finish a plain reply to wait for an exit notice. Reserve yield_turn for missing user input." \
        -p --prompt-stdin <"$task" >"$events" 2>"$log" || status=$?
    if [ "$move_state" = yes ] && [ -d .graff ] && [ ! -L .graff ]; then
        mv .graff "$OUT/$1" || setup_fail "Could not move the generated Graff state"
    fi
}

run_graff state
retry=""
if [ "$status" = 75 ]; then
    read_failure
    if delay=$(recovery_delay); then
        retry=", retried once after $reason"
        rm -f "$log" "$events"
        printf 'Initial exit 75, %s. Retrying before first reply.\n' "$reason" >"$OUT/recovery.txt"
        case "$reason" in
            TLS*)
                trust="system roots"
                if [ -n "${GRAFF_EXTRA_CA_CERTS:-}" ]; then trust="system roots plus runtime CA bundle"; fi
                printf 'TLS retry: %s, HTTPS over HTTP/1.1\n' "$trust" >>"$OUT/recovery.txt"
                export GRAFF_HTTP2=off
                ;;
        esac
        sleep "$delay"
        # Graff exclusively creates a new trajectory. Keep the old one separate.
        mv "$GRAFF_ATIF_PATH" "$OUT/first-trajectory.json"
        run_graff retry-state
        printf 'Retry exit %s\n' "$status" >>"$OUT/recovery.txt"
        if [ "$status" = 75 ]; then read_failure; fi
    fi
fi
detail=$(diagnose) || detail="diagnostics unavailable"
case "$status" in
    0) ;;
    2|143) fail HarnessExecutionError "Graff exit $status, $detail" "$status" ;;
    75) fail HarnessExecutionError "Graff exit 75, $reason$progress$retry" 75 ;;
    4) fail HarnessExecutionError "Graff exit 4, provider quota exhausted" 4 ;;
    77) fail HarnessExecutionError "Graff exit 77, authentication or access denied" 77 ;;
    78) fail HarnessExecutionError "Graff exit 78, provider rejected the request" 78 ;;
    137) fail HarnessKilledError "Graff was killed" 137 ;;
    *) fail HarnessExecutionError "Graff exited with code $status" "$status" ;;
esac
[ -s "$GRAFF_ATIF_PATH" ] || fail HarnessArtifactError "Missing native ATIF trajectory"
