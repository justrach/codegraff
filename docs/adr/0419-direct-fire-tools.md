# 0419. Give bundled Fire tools direct names

Status: accepted

## Context

[0418](0418-bundled-fire-tools.md) made a native kit available to shell
commands. The model could not discover that capability from its tool list.
In particular, the host and Fire versions of `fgrep` have different defaults.

## Decision

When the bundled kit verifies, expose `fgrep`, `ffd`, `fdu`, `fjq` and
`fawk` by name in the normal root catalog. Each takes an `args` array, for
example `fawk` with `{"args":["{print $1}","rows.txt"]}`. Check shell
permissions and hooks against a printable command, but pass the original
argument vector to the bundled executable directly. Do not search PATH,
interpret shell metacharacters, or retry with a different implementation.

Keep the existing shell routes for scripts. The SDK lists the optional
names even in source builds, but a missing or overridden kit does not enable
them. No-local-tools policy applies to both paths. Do not launch direct
calls in plan mode or from workers, which have separate sandbox rules.

## Consequences

The full catalog costs five small schemas; lean mode still omits them.
There is no extra prompt section or schema-loading round trip. Direct calls
use bounded foreground execution; pipelines and job control stay with shell.
