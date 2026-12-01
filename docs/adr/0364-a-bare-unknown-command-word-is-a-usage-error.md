# 0364. A bare unknown command word is a usage error, and `--version` is one line

Status: accepted 2026-11-30

## Context

`graff "prompt"` runs a one-shot prompt without `-p`. Any positional that is
not a subcommand was joined into that prompt, so a probe such as
`graff status --json` (there is no `status` command) sent the prompt "status"
to the model. Scripts and other agents that probe a CLI with conventional verbs
paid for a model call and got a model's answer instead of an error.

`graff --version` printed the version line and then the whole in-binary
"What's new" history (hundreds of lines). That was added deliberately so a
version check also showed release highlights, but scripts expect one line. The
Windows installer already had to read all of the output and keep only the first
line, because closing the pipe early made a working binary exit non-zero.

## Decision

`--version` / `-V` print exactly `graff <version>` and exit 0, on a terminal
and when piped. The history moved to `graff changelog` (the same text as
before, under the version line). `graff -p changelog` is a prompt.

Without `-p`/`--print`, when the positionals are a single token shaped like a
command name (a lowercase letter, then lowercase letters, digits or hyphens;
2 to 32 bytes) and that token is not a graff command, graff refuses it before
credentials, network, MCP or a session file when either:

- it is a conventional CLI verb graff does not implement:
  `status version help usage config configure settings init setup info env
  upgrade uninstall auth signin signout whoami sessions completion completions
  whatsnew whats-new`; or
- it is a near miss of a real command: optimal-string-alignment distance 1 to
  a 5–7 letter command name, or 2 to a name of 8 or more. Command names under
  5 letters (`key`, `mcp`, `tui`, `acp`, `lsp`, `bot`, `repl`, `peer`, `cube`,
  `keys`) are never suggested: they are one edit from ordinary words.

The refusal goes to stderr: `graff: unknown command '<word>'`, a "did you mean"
line when there is a match or a known graff spelling (`upgrade` → `graff
update`), and `to send it as a prompt: graff -p "<word>"`. The exit status is
1, the status every other graff usage error already uses (`std.process.fatal`:
unknown flag, missing flag value, unknown login target). `--help`, `--version`
and `--schema` still win over the refusal.

Everything else is unchanged: multi-word prompts, any prompt after `-p`, and
other single words (`graff hi`, `graff continue`, `graff test`). Words that
read as a coding request (`test`, `build`, `fix`, `run`, `debug`, `check`,
`review`, `list`, `ls`) are deliberately not reserved.

The command words live in one table (`src/cli_commands.zig`), which also
drives `is_subcommand`. The decision is the pure `cli_commands.route`, tested
as an argv table; a test iterates the command table so no reserved word can
shadow a real command. A command compiled out of the build (for example
`doctor` in a `-Dminimal` build) is refused as unknown instead of becoming a
prompt.

The rule lives in `args.parse`, the only place argv becomes a one-shot prompt,
so it covers plain one-shots, `--json`, and `--output-format stream-json`
alike. ACP clients, the SDKs and `graff serve` sessions send prompts as
protocol messages, never as argv, so they cannot hit it; graff's own child
invocations (bots, MCP `run_task`) already pass `-p`.

## Consequences

A typo or a probe costs nothing and says how to send the word as a prompt. The
cost is that a one-word prompt that happens to be a reserved verb or a near miss
needs `-p`; the reserved list is kept short for that reason. Anyone who read the
release history from `--version` now runs `graff changelog`. Adding a command
means adding it to the table; the table test fails if a reserved word collides
with it.
