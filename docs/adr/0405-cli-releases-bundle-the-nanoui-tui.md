# 0405. CLI releases bundle the NanoUI terminal client

Status: accepted 2026-12-10.

Supersedes the installed-only lookup policy in
[ADR 0245](0245-fullscreen-tui-is-an-external-client.md). The fullscreen UI
remains a separate ACP client; the line REPL is unchanged.

## Context

An older companion on the machine should not decide which UI ships with the
CLI. A first-run download also makes the launcher depend on the network and
can interfere with a separately managed installation.

## Decision

Stable and beta release builds for macOS and Linux on ARM64 and x86-64 verify
the SHA-256 of the pinned
[NanoUI release archives](https://github.com/justrach/nanoui/releases/tag/graff-tui-v0.1.0-rebuild.1)
before embedding the client executable. Ordinary source builds stay offline
and unbundled. Windows uses a manually installed client.

`graff tui` launches before engine startup. An absolute `GRAFF_TUI_BIN` path
wins. Otherwise use the embedded client when present, or look beside `graff`
and then on `PATH` when unbundled. Continue to accept and strip `--yes` for
compatibility; the launcher never downloads a client.

## Consequences

The released CLI is larger, but needs no separate TUI installation on supported
platforms. The first bundled launch needs a home directory to unpack into a
private per-user cache; subsequent launches reuse that copy. Personal and
desktop installations are left alone. Rendering and its tests stay in NanoUI.
