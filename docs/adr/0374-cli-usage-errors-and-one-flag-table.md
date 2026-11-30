# 0374. CLI usage errors exit 1 on stderr, and every flag is in one table

Status: accepted 2026-12-01

## Context

ADR 0364 made a bare unknown command word a usage error with exit status 1,
the status `std.process.fatal` already gave an unknown flag. The subcommands
did not follow it: `graff worktree bogus`, `graff servers bogus`,
`graff mcp bogus`, `graff keys bogus` and `graff key set` with an unknown
provider or a failed store printed their error or usage on stdout and exited
0, so a script could not tell a typo from success.

Flags drifted the same way. `--model=x` was an unknown flag while
`--orchestrator=` and `--unharnessed=` accepted `=`. `--help` omitted real
commands and flags, `--schema` listed about half the flags, and nothing
checked either list against the parser. Flags that belong to one command
(`--check`, `--port`, `--name`, …) were parsed globally, so `graff --check`
without `update` started a session and `--port` without `serve` was ignored.
`--until 250` and `--port 0` were accepted although the help says 0–100 and
1–65535.

## Decision

- **Usage and failure exit 1 on stderr.** An unknown action, a missing
  operand, or a failed operation in `graff worktree`, `servers`, `mcp`,
  `mcp status|reconnect|enable|disable`, `key` and `keys` writes to stderr and
  exits 1. Reports stay on stdout. `graff worktree` keeps status 2 (and
  stdout) for "nothing done" (`kept`, `⚠`); a status-1 text goes to stderr.
  `graff worktree list` and `prune` outside a repository are failures.
  `graff keys` with no action and `graff keys help` still print the usage on
  stdout with status 0. `graff title` with no prompt is refused before
  credentials are resolved.
- **One flag table.** `src/cli_flags.zig` lists every flag `args.parse`
  accepts, with its aliases, whether it takes a value, and the commands it
  belongs to. The parser looks each flag up there before dispatching, so a
  flag missing from the table is an unknown flag.
- **`--name=value` everywhere.** Every value-taking flag accepts
  `--name=value`, cut once at the first `=` (the value may contain `=`). An
  empty `--name=` is a missing value and never consumes the next argument. A
  switch given `=value` is refused (`--yolo does not take a value`), except
  `--orchestrator[=off|auto|on]` and `--unharnessed[=on|off]`.
- **Command-owned flags need their command.** `--check` (`update`, `lsp`),
  `--force` and `--beta` (`update`), `--host`, `--port` and `--token`
  (`serve`), `--name` (`remote-control`) and `--refresh` (`login`, `models`)
  are refused, naming the command, when positionals[0] is not one of their
  commands (`refresh` too). `graff models --refresh` now refreshes.
  `worktree` joins the commands whose arguments pass through unparsed, so
  `graff worktree remove <name> --discard` reaches the command, which now
  answers its own `--help`.
- **Documented ranges are enforced.** `--until` 0–100, `--port` 1–65535,
  `--experiment` 1–16 (and `--compact-at` 10–95, already enforced); the
  error names the value and the range. The count flags name the bad value.
- **Error text names graff's own commands.** `-p` with no prompt shows
  `graff -p "…"`; an unknown `graff key set` provider points at
  `graff key list`.
- **Drift is a test.** A test fails when a table flag is missing from
  `usage_text`, or from the `--schema` flag list unless it is command-owned or
  on a commented allow-list (`--help`, `--version`, `--schema`, the PTY
  self-test switches). Another fails when a command in
  `cli_commands.commands` is missing from `usage_text`. Adding flags to the
  `--schema` list is additive; the SDK generator does not read it.

## Consequences

Scripts can trust the exit status of these subcommands. Invocations that
used to "work" by doing nothing now fail: a command-owned flag without its
command (`graff --check`, `graff --port 9000`, `graff --refresh`, or
`graff --port 9000 mcp serve`, where the flag must follow `mcp serve`), a
switch with `=value`, an out-of-range `--until`, `--port 0`, and a global
flag placed after `graff worktree` (it now reaches the worktree command).
Error text that a caller read from stdout now arrives on stderr.
`graff harness-tree` keeps its own exit status 2 for usage. A new flag must
be added to the table, `--help`, and (unless allow-listed) `--schema` in the
same change.
