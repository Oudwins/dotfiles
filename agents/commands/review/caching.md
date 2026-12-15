## Errors

- **Don't cache errors as successes.** Failures are either not cached, or cached with a short TTL separate from the success TTL.
- **Invalidate by delete, not update.** On write, delete the cache key instead of setting the new value; deletes are idempotent and can't leave a stale value when concurrent writes land out of order.
- **Caches are bounded.** Every cache has a max size and/or a TTL; a module-level `Map` used as a cache with no eviction is a memory leak.

## Flags

- **Caches stay correct when their data changes.** Ask how each new cache is invalidated when the underlying data changes, and whether it can serve stale data.
- **Survive a cold cache.** Ask whether the backend survives a 0% hit rate after a deploy or flush, and whether concurrent misses for the same key are coalesced so only one request fetches it.
