## Errors

- **No N+1 or unbounded I/O.** No N+1 queries or calls, I/O inside loops, unbounded loops or queries, or blocking work on the request path.
- **Send only the data that is needed.** Queries, responses, payloads and props carry only the fields the consumer uses, never more.
- **Load the rest on demand.** Data that isn't needed yet is requested when the user needs it, not fetched up front.

## Flags

- **Prewarm data for likely next actions.** Ask whether data the user is likely to need next (the next page, a hovered link, a dialog they are about to open) should be prefetched so it's ready when they act.
