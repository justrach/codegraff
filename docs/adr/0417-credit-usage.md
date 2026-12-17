# 0417. Show credit usage without turning the agent into a checkout

Status: accepted 2026-12-17

## Context

One process can mix subscriptions, metered keys, local models and Codegraff
credits. Its total cannot tell a user how much credit remains. A fallback
allowlist alone also does not explain the change of payer after a credit limit.

## Decision

Show a separate credit tally by default only on the active Codegraff route.
Expose it as `usage.codegraffCredits` in the supplemental ACP usage event.
A valid gateway receipt replaces the estimate for that call; never represent
a price calculation as settled or incomplete information as a zero charge.
The website owns the balance, payments and account limits.

`--credit-budget` (or `GRAFF_CREDIT_BUDGET_USD`) is an optional process-wide
threshold on recorded credit spending. Check it before model sends, including
workers. Refuse unknown prices and incomplete credit totals under a budget;
skip auxiliary services that cannot be budgeted. A credit quota failure may
rotate to an otherwise eligible metered key only with explicit confirmation
in the terminal or ACP. Without a response, keep the original error.

## Consequences

Concurrent and in-flight work can exceed the threshold. Restarting resets it;
only the backend can guarantee an account limit. No balance polling, browser
launch or purchase is needed. See the offline cases in `src/credit_usage.zig`
and `src/providers_confirmation_tests.zig`.
