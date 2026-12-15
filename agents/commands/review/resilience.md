## Errors

- **Every remote call has a timeout.** HTTP, database, queue and SDK calls set connect and request timeouts instead of relying on a library default that may never fire.
- **Retries back off with jitter and stop.** Retry loops use capped exponential backoff with random jitter and a maximum attempt count; no fixed-delay or unbounded retries.
- **Retry at one layer only.** Don't wrap a call in a retry when the SDK, queue or caller already retries it; stacked retries multiply load when a service is already overloaded.

## Flags

- **Question new fallback paths.** Ask whether a fallback (a cache miss that hits the DB directly, a secondary provider) is exercised in normal traffic and can't overload what it falls back to.
