# 0399. Plan mode runs unlisted shell commands under the read-only sandbox

Status: accepted 2026-12-08

## Context

Plan mode and orchestrator Phase 1 admitted a shell command only when a
classifier recognised it as read-only. A command that only prints file
contents was refused when its form was not on the list
(`sed -n '1,1p' file`), while an equivalent listed form ran
(`cat file`). Each report added one more form to the list (#1906, #1993).
The decision was made on recognition, not on whether the command writes
(#2009). Read-only subagents already run any foreground command under an
enforced sandbox (ADR 0232).

## Decision

- In plan mode, a root foreground shell command that the read-only list
  does not recognise runs under the read-only sandbox instead of being
  refused (`readonly_sandbox.planAdmits`). The sandbox denies network
  access and every write outside one private scratch directory per graff
  process, which is also the command's `TMPDIR`.
- On macOS the plan profile also denies signals to processes outside the
  sandbox, Apple events, and launching `open`, `launchctl` and
  `osascript`. On Linux the existing namespace sandbox already isolates
  processes, the network and the temp directories.
- Recognised commands keep their own path: in-project reads run as
  before, and recognised reads outside the project still ask for the
  scoped approval. Unsupported Git query forms keep their explicit
  refusal. Background commands are still refused.
- A sandboxed command may read anywhere the user can, without a prompt,
  as a read-only subagent's command can.
- Where no sandbox is available (Windows, Linux without the sandbox
  helper), the list remains the gate.

## Consequences

Ordinary inspection works in planning without another list entry. A
sandboxed command runs without live output streaming and without being
parked in the background. A command that needs the network, or writes
outside its scratch directory, fails with the sandbox's denial and
belongs in the plan. The macOS profile is a deny-list on top of
allow-default: revisit if a side effect that is neither a file write, a
network call, a signal nor an Apple event needs closing.
