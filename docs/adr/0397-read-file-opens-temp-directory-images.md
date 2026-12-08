# 0397. `read_file` opens images in the system temp directories

Status: accepted 2026-12-08

## Context

Native file tools are confined to the working directory. An agent that
renders a page or chart with the shell usually saves the screenshot to a
temp directory, and the shell cannot hand pixels back to the model: only
`read_file` stages an image for the next request. A worker could therefore
take a screenshot and never look at it. The refusal text described only
what the root agent may do, so a subagent had no next step (#2010).

On the `claude-agent` provider a second defect hid the same images: the
images of a tool batch were sent with the batch's last result, and a
result marked as an error reaches the model as its text alone (#2012).

## Decision

- `read_file` opens a path outside the working directory when all of
  these hold: it is absolute with no `..`, it has an image extension, and
  both the path and its canonical target are inside a system temp
  directory (`/tmp`, `/var/tmp`, or the per-user temporary items directory
  under `/var/folders`, in either macOS spelling). The check is
  `temp_image_read.isAllowedRead`.
- Nothing else changes: writes, edits, non-image reads and every other
  path outside the working directory stay refused, for the root agent and
  for subagents. Windows is not covered.
- The refusal text names a step any agent can take: copy the file under
  the working directory and read it there.
- On `claude-agent`, a batch's images are sent with the last result that
  is not an error (`claude_agent_history.imageCarrier`).

## Consequences

An agent can check its own rendered output without knowing about the
confinement. In a session that prompts for shell reads, an image file in
a temp directory is now readable without a prompt; other users' files and
anything a symlink points to outside the temp roots are not. Revisit if
temp directories on a supported platform hold images that should not be
readable, or if another file type needs the same path.
