# Automatic release updates for user-owned installs

## Context

`graff update` and `/update install` only ran when a person asked. nanoharness
already checks for releases after start and installs eligible updates while
waiting for idle, with `HARNESS_AUTO_UPDATE` as its switch. A graff installed
into a user-writable location should not require a manual command to receive
security releases, while package managers, app bundles and development
checkouts must never be overwritten.

## Decision

- Only executables classified `supported` by `update_target.classify` are
  eligible. Homebrew/Nix/system package paths, `.app/Contents`, `zig-out`
  development builds, and the CodeGraff app's own managed
  `.harness/bin/graff` copy are left to their owners.
- An eligible process starts a detached updater after 20 seconds, then checks
  hourly on the wall clock. Failures back off at 60 s, 5 min, 15 min and
  30 min before returning to hourly.
- A newer stable release is downloaded through `update_service`, verified
  against its pinned `SHA256SUMS`, and atomically replaced with `Consent.auto`
  for the next launch. This process keeps its running binary and is never
  restarted.
- `GRAFF_AUTO_UPDATE` (or `HARNESS_AUTO_UPDATE`) controls automatic installs:
  unset or truthy enables, `notify` keeps only the cached notice, falsy values
  disable. `GRAFF_NO_UPDATE_CHECK` turns checking and installing off.
- The worker follows ADR 0336: it owns a private Io/allocator, never blocks
  startup, and exit does not join it.

## Consequences

Standalone `graff` installs receive releases without prompting while
long-running sessions continue uninterrupted. Automatic installs remain visible
through the existing update sidecar (`graff.version`) next launch, and waiting
for idle is unnecessary because replacement targets the next process rather
than the active one.
