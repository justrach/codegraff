# 0398. A one-shot that names its model keeps the root seat

Status: accepted 2026-12-08

## Context

Orchestrator Auto plans a non-trivial task on the session's model and then
hands the root seat to a cheaper model on the same provider. A one-shot
run (`graff -p --model <m> "…"`) went through the same hand-off: the first
shell call was refused by the read-only plan phase, and after
`exit_plan_mode` the rest of the turn ran on the next tier down from the
model the user had just named (#2011). The prompt of a one-shot is
usually the plan already, and a model given on the command line is a
choice, not a default.

## Decision

- When a one-shot run names its model with `--model`, Auto leaves the turn
  on the root seat: no plan phase, no hand-off
  (`orchestrator_mode.autoKeepsSeat`).
- An explicit `--orchestrator[=off|auto|on]` or `GRAFF_ORCHESTRATOR`
  decides instead, so `--orchestrator=auto` or `=on` with `--model` still
  plans and hands off.
- Interactive sessions, ACP sessions, and one-shots on the default model
  are unchanged.

## Consequences

A scripted run gets the model it asked for on every root call, and loses
the cheaper executor unless it asks for one. Revisit if one-shots on a
named model should plan by default again, or if the same rule should
apply to a model picked interactively.
