## Errors

- **Long operations don't hang.** Operations that can exceed the request timeout return `202` with a job ID and a status endpoint, stream or webhook.
- **Mutations are safe to retry.** Use idempotency keys or idempotent semantics.
- **Idempotency keys reject mismatched replays.** Store the key with the request parameters and response, return an error when a key is reused with different parameters, lock concurrent requests with the same key, and expire keys.
- **One error shape.** Every endpoint returns the same error shape with correct status codes, and validation errors name the invalid field.
- **Paginate lists with cursors.** List endpoints use opaque cursors over a deterministic order with a unique tie-breaker (e.g. `created_at, id`), with a default and a maximum page size. Offsets get slower the deeper you page and skip or repeat rows when data changes between pages.
- **Match existing endpoints.** Naming, casing, pagination, filtering and sorting follow the endpoints that already exist.
- **Rate limits return `429` with retry headers.**
- **Specs match the implementation.** OpenAPI specs, types and docs match what the endpoint does.

## Flags

- **Backward compatible or versioned.** Ask whether a change to a deployed public API breaks existing clients and needs versioning.
