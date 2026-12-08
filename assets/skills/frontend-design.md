---
name: frontend-design
description: Design and visually verify web, desktop, or mobile UI. Load BEFORE building or restyling pages, components, layouts, or design systems.
---

# frontend-design

High-craft interfaces come from clear hierarchy, restrained tokens, real state
coverage, and inspecting rendered pixels before finishing.

## 1. Read the existing system first

Before writing CSS, JSX, SwiftUI, or native layout code, inspect the repo's
existing theme tokens, typography scale, spacing step, corner radii, and shared
UI primitives.

- Extend existing components and semantic tokens instead of inventing parallel
  palettes, ad-hoc font sizes, or one-off button styles.
- Check both dark and light themes when the app supports them. Never hardcode a
  color literal where a theme surface or foreground role exists.

## 2. Commit to a clear visual thesis

For greenfield UI or major redesigns, state a concise visual direction before
implementing:

- **Typography & hierarchy**: establish distinct display, body, and caption
  roles with clear weight/size contrast and comfortable line heights. Use
  tabular numerals (`tabular-nums`) for metrics, counters, and tables.
- **Color restraint**: ground layouts on clean neutral surfaces, keep one
  purposeful accent for primary actions/focus, and reserve red/amber/green for
  semantic status. Avoid unrequested rainbow gradients, neon glows, or
  decorative status pills.
- **Layout & density**: align elements on a consistent 4/8 px rhythm, keep
  corner radii concentric (`inner = outer - padding`), and give primary tasks
  room to breathe instead of wrapping every group in nested cards and borders.
- **Contrast & hit targets**: target WCAG AA contrast (`>= 4.5:1` for body text,
  `>= 3:1` for large text and interactive chrome) and comfortable controls
  (`>= 32 px` desktop, `>= 44 px` touch).

## 3. Cover real states and breakpoints

Do not design only for the ideal desktop screenshot:

- Check empty, loading, error, disabled, focus-visible, and overflow/long-text
  states (wrap or ellipsize intentionally; never clip silently).
- Verify desktop (`1440 px`), tablet (`768 px`), and mobile (`390 px`) layouts
  so headers, toolbars, and tables adapt without horizontal overflow.

## 4. Visually verify rendered output

A passing build or typecheck does not verify visual quality. Before declaring a
UI change done:

1. Start or target the live dev server / renderer and capture screenshots at
   desktop and mobile widths (plus dark and light modes when applicable).
2. Inspect the screenshots with `read_file` to catch clipping, overlap,
   misalignment, contrast failures, or broken proportions.
3. Fix every visual defect you spot and re-capture to confirm the fix.

## 5. Present deliverables to the user

`read_file` is private to your context — its output stays collapsed in the
client. When showing a finished design or visual comparison to the user:

- Call `show_image` for user-visible images. Use `Before: <label>` and
  `After: <label>` captions on paired shots so clients can render an interactive
  side-by-side / split comparison.
- If `show_image` is unavailable or fails, state the saved file path plainly
  instead of implying the image is already visible inline.
