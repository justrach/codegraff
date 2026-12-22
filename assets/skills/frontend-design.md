---
name: frontend-design
description: Design and visually verify web, desktop, or mobile UI. Load BEFORE building or restyling pages, components, layouts, or design systems.
---

# frontend-design

Good interfaces come from a specific point of view, real content, covered
states, and looking at the rendered result before you call it done. Work in
this order: read what exists, commit to a direction, build, look, fix.

## 1. Existing product: extend it

Find the theme tokens, type scale, spacing step, radii and shared components
before you write any markup, and open one or two finished screens.

- Reuse those components and semantic tokens. No parallel palette, no one-off
  font size, no color literal where a theme role exists.
- Match the density and tone already there. A new direction is for new work, or
  for when the user asks for one.
- If the app has light and dark themes, both are part of the task.

## 2. New work: commit to a direction first

Write the direction down in a few lines before the first tag:

- **Subject**: who this is for, what they came to do, and one concrete thing
  from their world (a material, an instrument, a document, a place) the design
  can borrow from.
- **Palette**: 4 to 6 hex values with a job each. One color leads.
- **Type**: named families for display and body, and the size steps (5 to 7).
- **Layout**: the grid, and the one thing on the first screen that is memorable.
- **Motion**: what moves and why, or nothing.

If the brief is open and the user is there to choose, offer about four
directions that differ in layout, type and color, not four tints of one layout.
Otherwise pick one and say which.

### Defaults that make a page look generated

You will drift toward these. Use one only if the brief or the subject asks for
it, and not because it came first:

- cream or off-white background (around `#F4F1EA`) with a terracotta, rust or
  amber accent
- near-black background with one acid-green or orange accent
- large serif headline with one word in italics or in the accent color
- small uppercase, letter-spaced or monospace label above every heading
- `01 / 02 / 03` numbering on things that have no order
- every section the same: label, heading, three equal cards with an icon
- pill buttons and pill badges everywhere; cards inside cards
- purple-to-blue gradients, gradient text, glows, glass blur
- Inter, Roboto or Arial because nothing else was chosen
- a stat row with invented numbers, quotes from invented customers

Replacing one item with another on this list is not a direction. After you have
a plan, ask: would the same page come out for a different client? If so, change
the part that is generic.

## 3. Build

- **Hierarchy**: one thing per screen is most important, and size, weight and
  space say so. Prefer space and alignment to boxes and rules.
- **Type**: body 16 to 18 px, line height 1.4 to 1.6, lines of 45 to 75
  characters; tighter leading on large headings. `text-wrap: balance` on
  headings, tabular numerals in tables and counters.
- **Fonts**: load a webfont only if the page may use the network or the file is
  in the repo. Otherwise name a real system stack. An unloaded family falls
  back silently.
- **Color**: body text at 4.5:1 or better, large text and control edges at 3:1.
  Muted labels and accent-colored small text are what usually fails. Status
  colors mean status only.
- **Space**: one step (4 or 8 px) throughout. Inner radius = outer radius minus
  padding.
- **Copy**: write the real words. Labels say what happens ("Reserve a place",
  not "Get started"). No filler paragraphs, and no invented facts, metrics or
  testimonials presented as true.
- **Images**: use real assets, or draw what the subject needs in SVG or CSS. An
  empty grey box is not finished.
- **Interaction**: hover, focus-visible, active and disabled on every control;
  empty, loading, error and long-text states where data can cause them.
- **Phones**: `<meta name="viewport" content="width=device-width">`, controls
  44 px tall, no hover-only features, navigation that still works.
- **Motion**: `transform` and `opacity`, 150 to 300 ms for feedback, one
  composed entrance at most, all of it behind `prefers-reduced-motion`. Content
  must be readable if the script or the observer never runs.
- **Structure**: one `h1`, no skipped levels, landmarks, labels on inputs,
  `alt` text.

## 4. Look at it, then fix it

A passing build says nothing about how a page looks. For web pages use
`web_qa`; it takes a local URL or an `.html` path:

```json
{"url": "site/index.html", "viewports": ["1440x900", "390x844"], "full_page": true}
```

It returns screenshots plus an audit: overflow, contrast failures, fonts that
fell back, clipped text, crowded tap targets, heading order, console errors, and
the type sizes, colors and radii in use. Then:

1. Fix every audit finding, or decide on purpose that it stays.
2. Look at each screenshot as a critic. What is the eye drawn to first, and is
   that right? What is misaligned, cramped, empty or repeated? Which part still
   looks like a template? Name the three weakest things and fix them.
3. Many sizes or near-identical colors in the inventory mean the scale was not
   followed. Collapse them.
4. Check states: `click` opens a menu, tab or dialog before the shot, `hover`
   shows a hover style, `color_scheme: "dark"` renders the other theme,
   `selectors` measures an element.
5. Render again after the fixes. Stop when a pass finds nothing worth changing,
   usually after two or three.

If `web_qa` is unavailable, or the UI is native, capture screenshots with what
the project has and open them with `read_file`. If nothing could be rendered,
say so; do not report the look as checked.

## 5. Show the user

`web_qa` and `read_file` images are private to you. To show a finished design
or a comparison, call `show_image`. Caption paired shots `Before: <label>` and
`After: <label>` so clients can put them side by side. If `show_image` is
unavailable or fails, give the saved file path and do not imply that the image
is visible.
