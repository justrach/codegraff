# 0422. Whoever builds a page looks at it, and the audit says what is wrong

Status: accepted 2026-12-22

## Context

`web_qa` and the `frontend-design` skill were root-only: a worker's catalog is
the compile-time base set, and only the root prompt lists bundled skills. Pages
are usually delegated, so the agent writing the markup had no renderer and no
sign that the skill exists. Whether it checked its page varied from run to run.

The tool also hid problems. A page without a viewport tag was measured at the
requested phone width, a full page came back as one image too tall to read,
reveal-on-scroll content was captured invisible, a font that never loaded was
reported by its declared name, an invalid selector read as "0 matches", and the
result followed the machine's light or dark setting. Contrast was not measured.
Where the OS keychain could not answer, no page loaded and the tool timed out.

## Decision

- A child whose brief is web page work gets `web_qa` and a short note naming the
  skill and the render step (`src/worker_web_qa.zig`). The grant follows the
  brief, once per run, and survives a resume. Other children keep their catalog
  and pay nothing. A read-only child gets it only when the brief is about looks.
  Hard policy, judges and synthesis are unchanged.
- `web_qa` emulates a phone below 768 px, pins the color scheme (`color_scheme`),
  waits for fonts and one-shot animations, scrolls a full page before capture,
  and cuts it into at most four readable parts. `click` and `hover` reach states.
  A click that leaves the local site is an error, and a click is an action: it
  needs approval at the root, is refused to a worker without that approval, and
  is refused in plan mode and to read-only children. Rendering stays a read.
- The audit (`src/web_qa_audit.js`) reports contrast, fallback fonts, clipped
  text, crowded targets, heading order and the sizes, colors and radii in use.
  It does not guess: text over images, gradients, overlapping layers or in SVG
  is counted as not measured and left to the screenshot.
- The skill asks for a written direction before markup, names the defaults to
  avoid, and ends in a render, critique and fix loop.
- Claude 5.6 seats: an Opus 5.6 root delegates to Sonnet 5.6; a Sonnet 5.6 root
  keeps the existing frontier model. A reply stopped because output did not
  match its schema is discarded, none of its calls run, and the request is sent
  once more with the tool form of structured output.

## Consequences

A page worker makes at least one more call and carries images. The brief is
matched by words, so an unusual phrasing misses the grant and a mention of HTML
can trigger it; both are cheap. Default models are unchanged. Contrast uses the
WCAG 2 formula on flat colors only. Revisit the word lists if children gain the
root's skill catalog.

## Amendment (2026-12-23)

Chrome will not start with its sandbox as root, or where user namespaces are
off. Most containers are one or both, so `web_qa` failed there. The driver still
starts Chrome with the sandbox. Only when Chrome exits saying it has none does
the driver start it once more with `--no-sandbox`, and the report says so. Any
other early exit is an error, not a retry. Always passing the flag was rejected:
it would drop the sandbox on machines that have one. CI runs
`scripts/test-web-qa-chrome.py` against a real browser as a user and as root.

## Amendment (2026-12-23, one-shots)

`--lean`, the default for `-p`, left `web_qa` and the skill out of the root
catalog and out of the listing of tools that can be loaded. The worker grant
asked the same catalog, so a page worker started from a one-shot did not get the
tool either. Models then drove a browser through the shell, or did not look.

A request for web page work now loads `web_qa` and `skill` with the turn's first
request and carries the page worker's note (`src/mcp_preload.zig`). The same
words decide it. Outside `--lean` both are already listed, so they load this way
only before the session's first reply, when no cached prefix can be lost. The
worker grant asks whether the session may render, not what the root catalog
shows. Other one-shots keep their small catalog.

Checked with a model that has no image input, on four page briefs, each built
twice before and after. The report alone removed the faults it measures: contrast
failures, sideways overflow and heading order. Judges who saw only the pictures
found no difference in looks, and a page took more time and tokens. What
screenshots add for a model that can see them is still unmeasured.
