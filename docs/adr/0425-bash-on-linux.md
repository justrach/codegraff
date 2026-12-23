# 0425. Model commands run in bash on Linux

Status: accepted 2026-12-23

## Context

Every command ran as `/bin/sh -c`. On macOS that is bash. On Debian and Ubuntu
it is dash, and on Alpine busybox. Models write bash, and so do people who paste
a command into a prompt. Dash rejects arrays, `[[ ]]`, `source`, `<( )` and
here-strings, which costs a retry (busybox takes some of these). Other forms it
accepts and runs differently: `mkdir {a,b}` makes one directory with that name,
and `cmd &> log` runs in the background, leaves the log empty and reports exit
0, so a failing test run reads as a pass.

Bash also expands braces. The read-only gate split a command on spaces and
checked each word, so `rg x {--pre=./ev,src}` or `cat {/etc/passwd,a}` passed as
one harmless word and became an option or an outside path. This already applied
on macOS.

Background jobs depended on `lsof`, which minimal Linux installs do not have.
Without it no job could be shown not to be a server, so an idle job was never
stopped, every job outlived the session, and `graff servers` listed no ports.

## Decision

- `src/posix_shell.zig` picks the shell once at startup. Linux and the BSDs use
  `/bin/bash`, then `/usr/bin/bash`, then an absolute PATH entry, else `/bin/sh`.
  Foreground commands, background jobs, their exit receipt and the read-only
  sandbox all use it.
- The tool description names the shell in use. Without bash it says so and lists
  the forms neither dash nor busybox accepts.
- `isSimple` and the quote-aware plan reader refuse a word a shell could
  brace-expand: `{`, then `,` or `..`, then `}`. Balanced matching is not enough,
  since bash expands `{a},b}`. `@{u}..HEAD`, `stash@{1}` and quoted patterns
  still pass. The Lean model, its port and the fixture carry the same rule.
- macOS stays on `/bin/sh`. Hooks, eval commands and workspace scripts stay on
  `/bin/sh` everywhere: people wrote those for it.
- On Linux `src/linux_sockets.zig` reads sockets from `/proc` and `lsof` is not
  used. A job is stopped only when each live process in its group could be read
  and holds no internet socket. Anything unreadable or unfamiliar keeps it.

## Consequences

One or two file checks at startup. Bash reads `BASH_ENV` when it is set, as it
does for any other non-interactive bash. A read-only command with an unquoted
brace list now asks first. Rejected: telling the model to write POSIX sh, which
does not help pasted commands and leaves the silent cases silent; and
`bash --posix`, which changes how some failures exit.
