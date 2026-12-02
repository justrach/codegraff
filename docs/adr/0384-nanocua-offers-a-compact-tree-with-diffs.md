# 0384. nanocua offers a compact tree with diffs, opt-in

Status: accepted 2026-12-02. Extends [0318](0318-nanocua-keeps-text-and-opts-in-to-geometry.md).

## Context

An agent reads an app's tree, acts, and reads it again. With the lines format
every read is the whole tree, however little changed. A compact accessibility
text format compatible with Percepisco's (MIT) prints one tab-indented line per
element, `<id>[ <role>][ (<traits>)][ <details>]`, with the app's own role names,
selection, disclosure and settable traits, help, identifiers and secondary
actions, and after the first read of an app only what changed: `~` changed,
`+` added, removed ids as ranges. Elements that stay in order under the same
parent keep their ids.

The format prints more about each element than the lines format, so a whole
tree is not always smaller: on a system calculator it was about twice the
lines format's size, while a repeated read was a fifth of it. No task-success
evidence exists yet for either format against the other.

## Decision

`get_ui_tree` takes `format: "compact"`; `"lines"` stays the default and is
unchanged. `diff` (default true) compares with the previous compact tree sent
to the same connection for the same app; `diff: false`, another app, or a lines
read in between sends the whole tree, numbered from zero. The printed ids are
the refs `click`, `type_text`, `scroll` and `set_value` take, valid until the
next `get_ui_tree`. `include_frames` and `interactive_only` stay with the lines
format; the compact format refuses them rather than ignoring them. Secure
fields print the app's bullets, a mask or their placeholder, never their text
(digits included) or selection.

The formatter is pure (`axtext*.zig`) and tested on made-up trees, including
examples from Percepisco's own tests reproduced byte for byte. The macOS capture
(`mac/ax_compact.zig`, `mac/ax_read.zig`) batches attribute reads, falling back
to single reads when an app rejects the batch.

## Consequences

The default changes only with evidence: the same tasks run under both formats
(the [utility comparison](../../apps/nanocua/evals/utility/README.md) with a
compact policy) must show equal or better completion at lower total
observation size. A compact read costs more accessibility calls per element
(actions, settable checks), so it is slower than a lines read of the same app.
Rules that need extra calls in Percepisco (whether a blank element accepts
focus, scroll-bar presence for page actions, collection slices from geometry)
are decided from the fields already read, so some trees differ from its output.
