## Errors

- **No dependency cycles.** Dependencies point the right way between layers: lower layers never import from higher ones (e.g. domain code doesn't import from UI or route handlers).

## Flags

- **Prefer duplication over the wrong abstraction.** Ask whether a shared helper that gains a parameter or flag to serve one more caller should be inlined back into its callers. Don't abstract code that is only coincidentally similar, or for reuse that doesn't exist yet.
- **Coupling and cohesion.** Ask about hidden shared state, logic that sits in the wrong module, and responsibilities that should be separated.
- **Blast radius.** When shared code with many callers changes behaviour, ask whether every caller expects the new behaviour.
