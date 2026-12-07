## Errors

- **Long operations don't hang.** Operations that can exceed the request timeout return `202` with a job ID and a status endpoint, stream or webhook.
- **Mutations are safe to retry.** Use idempotency keys or idempotent semantics.
- **One error shape.** Every endpoint returns the same error shape with correct status codes, and validation errors name the invalid field.
- **List endpoints are paginated and bounded.**
- **Match existing endpoints.** Naming, casing, pagination, filtering and sorting follow the endpoints that already exist.
- **Specs match the implementation.** OpenAPI specs, types and docs match what the endpoint does.

## Flags

- **Rate limits return `429` with retry headers.**
- **Backward compatible or versioned.** Ask whether a change to a deployed public API breaks existing clients and needs versioning.
