# 0418. Bundle verified Fire tools without shadowing host commands

Status: accepted

## Context

The CLI ships as a single executable. Installing sidecars separately would
make the result depend on which installer or updater ran. Fire v0.0.3.10
publishes a native kit only for Apple Silicon. Other implementations have
different flag and search semantics, so they are not substitutes.

## Decision

Stable and beta builds bundle only native Fire kits with a pinned upstream
archive digest. No native pin means no kit and no Fire download. A failed
verification of a pinned kit fails the build. GF02 contains five executables,
`LICENSE`, `VERSION` and `SHA256SUMS`. For offline testing, `release_fire.py
--local-archive` accepts a trusted native kit outside the release cache.
Ordinary source builds remain unbundled. Before tool execution the CLI stages
the kit in a private, content-addressed directory under the user's home,
publishes it atomically and verifies the cached files before using them.
There is no runtime download. An existing `GRAFF_FIRE_TOOLS` value, including
`0`, prevents automatic selection; an explicit path remains a shell variable.

Do not add the kit to PATH. After ordinary tool gates, route direct `ffd`,
`fdu`, `fjq` and `fawk` invocations and a narrow fixed-string single-file
count to the kit. Always pass `-F` for literal counts. Preserve the command
as requested for approval and job history. Never retry on nonzero exit, or
rewrite a sandboxed command. Keep the host fallback for unsupported syntax,
an unavailable kit, unsupported OS versions and invalid caches.

## Consequences

The CLI is larger and verifying the cache costs local I/O. Shell startup
requires neither a separate toolchain nor changed user configuration. This
is not a blanket replacement for grep, fd, du, jq or awk; additional automatic
routes require compatible flags, output and exit behavior across targets.
