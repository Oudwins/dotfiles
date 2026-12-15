# Review inngest code

Consult the docs for best practices in addition to this document.

## Errors

- validates event data inline instead of using a helper like `eventType`
- **Put every side effect inside `step.run`.** The function body re-runs for each step, so a DB write, API call or send outside a step runs more than once.
- **Make every step idempotent.** Steps retry, so each must be safe to run twice. Pass an idempotency key derived from the event to external APIs that accept one.
- **Commit database writes before calling a foreign system.** Persist local state in its own step before calling an external API, and treat sending events or queue messages as a call that can fail.
- **Enqueue jobs and events transactionally.** A job or event that depends on a DB write is staged in the same transaction (an outbox table) or sent from a step after the write commits; never from inside an open transaction, and never best-effort after commit.
- **Keep step IDs stable.** Don't rename step IDs in a deployed function or build them from timestamps or input; ship incompatible rewrites as a new function. A renamed step re-runs its side effects in runs already in progress.
- **Mark permanent failures non-retriable.** Throw `NonRetriableError` for errors another attempt can't fix (validation, 4xx, missing record), and `RetryAfterError` when upstream says when to retry.

## Flags

- **Scope concurrency per tenant.** Ask whether a function calling a shared resource needs a concurrency key (e.g. `event.data.customerId`) and a limit shared with other functions hitting the same API, so one customer's spike doesn't delay everyone.
