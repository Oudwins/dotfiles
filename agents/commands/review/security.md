Report exploitable paths with evidence, and keep confirmed issues separate from assumptions.

## Errors

- **Check auth on every entry point.** Every new route, handler, job or action checks authentication and authorisation.
- **Validate input at trust boundaries.** Data from users, clients, webhooks or third parties is parsed before use (see "parse, don't validate" in [General](general.md)).
- **Keep secrets and sensitive data in their place.** No secrets in code or logs, and sensitive data never reaches the wrong users or third parties.
- **Authorise the specific object.** Handlers that load a record by ID check that the caller owns it or shares its tenant, and deny by default.
- **Allow-list writable fields.** Never spread a request body into an ORM create or update; pick the fields explicitly.
- **Guard fetches of user-supplied URLs.** Allow-list hosts, reject private, loopback and metadata IPs after DNS resolution, and disable redirects.
- **Verify webhooks properly.** Check the signature over the raw body with a constant-time compare and a timestamp tolerance, dedupe by event ID, don't assume ordering, and return 2xx before slow work.

## Flags

- **Dependency and infrastructure changes.** Ask whether a new dependency or infrastructure change widens access or adds unsafe defaults.
