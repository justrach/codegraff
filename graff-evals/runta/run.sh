#!/bin/sh
# Runta copies the Gist as plain text. Use sh for both entry points.
set -eu
URL=https://github.com/justrach/codegraff/releases/download/runta-b78ba23ff/graff-x86_64-linux
SHA256=93a757d000f519233f54397e55b74d00781bcbc78211f20bd0b54ecb519b16c1
VERSION=v0.302.74.115-1-gb78ba23ff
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

prepare_download() {
    if { have curl || have wget; } && {
        [ -s /etc/ssl/certs/ca-certificates.crt ] || [ -s /etc/ssl/cert.pem ] ||
        [ -s /etc/pki/tls/certs/ca-bundle.crt ] || [ -n "${SSL_CERT_FILE:-}" ]
    }; then
        return
    fi
    # Some task images contain only a base OS. Bootstrap HTTPS there only.
    if have apt-get; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o Acquire::Retries=2 -qq update ||
            install_fail "apt-get update failed (exit $?)"
        apt-get -o Acquire::Retries=2 -qq install -y --no-install-recommends ca-certificates curl ||
            install_fail "apt-get could not install curl and CA certificates (exit $?)"
    elif have apk; then
        apk add --no-cache ca-certificates curl ||
            install_fail "apk could not install curl and CA certificates (exit $?)"
    elif ! have curl && ! have wget; then
        install_fail "Need curl or wget and CA certificates to fetch Graff"
    fi
}

install_graff() {
    unset RUNTA_MODEL_API_KEY
    [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] ||
        install_fail "The pinned build requires Linux x86-64"
    prepare_download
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
    *) setup_fail "Unsupported model for this contract" ;;
esac
case "$effort" in low|high|max) ;; *) setup_fail "Invalid reasoning effort" ;; esac
prompt=$(cat "$task") || setup_fail "Cannot read the problem statement"
case "$prompt" in *[![:space:]]*) ;; *) setup_fail "Empty problem statement" ;; esac

umask 077
mkdir "$OUT" || setup_fail "Cannot create a fresh output directory"
export GRAFF_ROUTER_CONFIG="$OUT/router.json" GRAFF_MCP_CONFIG="$OUT/mcp.json"
export GRAFF_ATIF_PATH="$OUT/trajectory.json" GRAFF_REASONING_EFFORT="$effort"
cat >"$GRAFF_ROUTER_CONFIG" <<JSON
{
  "id":"runta", "base_url":"$base", "env_key":"RUNTA_MODEL_API_KEY",
  "default_model":"$model", "context_window":1048576, "max_output_tokens":131072,
  "takes_effort":true, "reasoning_effort_only":true
}
JSON
printf '%s\n' '{"mcpServers":{}}' >"$GRAFF_MCP_CONFIG"
export GRAFF_NO_PLUGINS=1 GRAFF_NO_TELEMETRY=1 GRAFF_NO_UPDATE_CHECK=1
export GRAFF_BEHAVIOR_UPLOAD=off GRAFF_BEHAVIOR_TRACE=off GRAFF_FLEET=off
export GRAFF_HOSTED_COMPACT=0 GRAFF_LEARN_AUTO=off NO_COLOR=1
unset GRAFF_TOOL_ENV_PASS

# Runta only receives the error file. Never copy raw provider text, command
# output, paths or credentials into it. Graff already retries individual calls.
transient_failure() {
    reason="transient failure"
    progress=""
    while IFS= read -r line; do
        case "$line" in
            "note: "*" tool call(s) completed before the failure"*) progress=", tools already ran" ;;
            "turn failed (transient_failure): "*)
                case "$line" in
                    *"server error (5xx)"*|*"HTTP 5"[0-9][0-9]*|*ServerError*) reason="provider server error (5xx)" ;;
                    *status=429*|*"HTTP 429"*) reason="provider rate limited (429)" ;;
                    *rate_limit*|*RateLimited*|*"rate limited"*) reason="provider rate limited" ;;
                    *overloaded*|*"temporarily unavailable"*) reason="provider unavailable" ;;
                    *UnknownHostName*|*NameServer*|*HostNameResolution*) reason="DNS failure" ;;
                    *Tls*|*Certificate*|*CaWarmFailed*) reason="TLS connection failed" ;;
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
    fail HarnessExecutionError "Graff exit 75, $reason$progress" 75
}

move_state=yes
if [ -e .graff ] || [ -L .graff ]; then move_state=no; fi
status=0
log=$OUT/graff.stderr
trap 'rm -f "$log"' EXIT
"$ROOT/bin/graff" --no-resume --no-subagent-tier --no-orchestrator --no-telemetry \
    --learning-privacy local --model "runta/$model" -p -- "$prompt" </dev/null 2>"$log" || status=$?
if [ "$move_state" = yes ] && [ -d .graff ] && [ ! -L .graff ]; then
    mv .graff "$OUT/state" || setup_fail "Could not move the generated Graff state"
fi
case "$status" in
    0) ;;
    75) transient_failure ;;
    4) fail HarnessExecutionError "Graff exit 4, provider quota exhausted" 4 ;;
    77) fail HarnessExecutionError "Graff exit 77, authentication or access denied" 77 ;;
    78) fail HarnessExecutionError "Graff exit 78, provider rejected the request" 78 ;;
    137) fail HarnessKilledError "Graff was killed" 137 ;;
    *) fail HarnessExecutionError "Graff exited with code $status" "$status" ;;
esac
[ -s "$GRAFF_ATIF_PATH" ] || fail HarnessArtifactError "Missing native ATIF trajectory"
