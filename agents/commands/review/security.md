Report exploitable paths with evidence, and keep confirmed issues separate from assumptions.

## Errors

- **Check auth on every entry point.** Every new route, handler, job or action checks authentication and authorisation.
- **Validate input at trust boundaries.** Data from users, clients, webhooks or third parties is parsed before use (see "parse, don't validate" in [General](general.md)).
- **Keep secrets and sensitive data in their place.** No secrets in code or logs, and sensitive data never reaches the wrong users or third parties.

## Flags

- **Dependency and infrastructure changes.** Ask whether a new dependency or infrastructure change widens access or adds unsafe defaults.
