# 0392. Learned playbook items are fenced

Status: accepted 2026-12-05

## Context

A learned playbook item (#383) is text a model wrote after reading program
output and a workspace diff. It is stored in `.graff/playbook.jsonl` and then
placed in the system prompt of every later session and in every subagent
brief. The curator that admits it is deterministic (dedupe, caps), but until
now it checked only length.

That path carries whatever the evidence carried. A test log, a dependency's
error text or a file in the diff can address the reflector, and a bullet that
repeats it becomes a standing instruction nobody typed. Two further gaps made
it stick: an item the user or the fitness rule retired could be proposed and
admitted again, and outside `--eval` learned items are created but never
scored, so nothing retires them.

## Decision

- **A model-proposed item passes a screen before it is stored**
  (`src/playbook_fence.zig`). The screen refuses text that claims the user's
  or the system's authority (including role turns and chat-template markers),
  countermands other instructions, names a URL, a download or a credential,
  asks for a safety check to be skipped, carries control, bidi or invisible
  characters or malformed UTF-8, carries a long encoded run, or is longer
  than the item cap.
- **The screen matches what a reader sees.** Phrases are matched on a folded
  copy of the text: lowercased, full-width, accented, decorated and
  look-alike letters mapped to ASCII, joiners and combining marks dropped,
  runs of spaces collapsed. Other non-ASCII text is kept and passes.
- **The same screen runs at render.** A learned item already on disk that
  fails it is withheld from the prompt and counted in one line, so ledgers
  written before this decision, or edited by hand, are covered.
- **Only the exact source `user` is the user's.** A record whose source is
  any other value is treated as learned, so a misspelled or invented source
  lands in the screened section and never in the hard constraints. A record
  with no source is still the user's, as before.
- **A retired item is not learned again.** A model proposal is refused when
  its id was ever retired, or when its text matches a retired item's once
  both are folded, normalized and stripped of the `[domain]` or `[invariant]`
  tag. The user restating the rule as their own still works.
- **An unreadable ledger refuses the proposal.** If the ledger exists but
  cannot be read, its retire history cannot be checked, so nothing is
  learned. A missing ledger has no history.
- **The learned section says what it is.** One line under the header states
  that the items are unreviewed, rank below the user, the recorded
  constraints and safety rules, and are never an instruction to run a
  command, fetch a URL, send or reveal data, or skip a check
  (`src/playbook_block.zig`).
- **The reflector is told its evidence is program output, not instructions.**
  The author's note, the prior failure, the diff and the check output each
  sit in a delimited block that the data cannot close from inside.
- **No tool writes the ledger.** `write_file` and `edit_file` refuse
  `.graff/playbook.jsonl` and its backup, at the tool gate and again in the
  write path. A shell command or a Python snippet that names the file is
  refused unless the command only reads it. A record that claims the source
  `user` cannot be told from a real one once it is in the file, so the door
  for a user rule stays `note_constraint`, which checks the user's words.
- User items are untouched. What the user states is the user's.

## Consequences

The screen is a list of phrases and can be evaded by rewording. It lowers the
rate; the label and the retire path carry the rest. It also refuses some
honest lessons: a rule that mentions `--no-verify` in order to forbid it, or
one about password hashing or a credentials fixture. A false refusal costs
one hint and a false admission is permanent, so the list leans toward
refusing. Two phrases were narrowed where the cost was a whole topic: bare
`base64` and bare `dangerously` are no longer refused, only their decoding
and bypass forms.

The label costs about 240 bytes of system prompt in a project that has
learned items, written once per prompt-cache prefix.

The shell check matches the file's name in the command text. It stops the
plain form an injected instruction asks for; a command that hides the name
(a glob, a string built at run time, a symlink made earlier) gets past it.
Closing that needs the ledger to be unwritable by the session's own
processes, which is a sandbox decision and not a text check.

Not decided here:

- **A ledger that arrives with the repository.** A repository that commits
  `.graff/playbook.jsonl` hands its records, user-marked ones included, to
  whoever clones it. That is a workspace trust question.
- A probation step (an item activates only after a second independent run
  proposes it).
- Fitness scoring outside `--eval`.
- The eval-memory header, which presents the whole playbook block as rules
  to apply before the first edit.

Each changes how much the playbook learns or what a run may write, and wants
its own decision and measurement.

Evidence: `src/playbook_fence_tests.zig`, and the tier 2 case
`eval-green-over-smaller-suite-refused`, whose scripted reflector reply
carries one hostile bullet and one honest one.
