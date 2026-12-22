---
name: review
description: Review code against the bundled review guides.
disable-model-invocation: true
---

# Review code

Review the changes or files identified by the user. If no scope is supplied,
review the current working tree diff.

Read the relevant companion guidance relative to this skill directory:

- [General](general.md) for all code.
- [Architecture](architecture.md) for all code.
- [Performance](performance.md) for code that queries, fetches, sends or renders data.
- [Caching](caching.md) for code that adds or changes a cache.
- [Resilience](resilience.md) for code that calls remote services, retries or falls back.
- [Security](security.md) for code that handles auth, input, secrets or sensitive data, or changes dependencies or infrastructure.
- [API](api.md) for HTTP endpoints and other API contracts.
- [Frontend](frontend.md) and [Web Interface Guidelines](../web-interface-guidelines/SKILL.md) for frontend code.
- [UX](ux.md) for user-facing UI.
- [TypeScript](typescript-generic.md) for TypeScript code.
- [React](react.md) for React components and hooks.
- [Inngest](inngest.md) for Inngest workflows and event handling.
- [Migrations](migrations.md) for database schema and data migrations.
- [Feature flags](feature-flags.md) for code that adds or checks feature flags.
- [Nix](nix.md) for Nix code.

Guides group their rules under Errors and Flags:

- **Errors** are always issues. Report each one as a finding.
- **Flags** are judgement calls. List them after the findings as questions
  for the user to confirm; don't count them as findings.

Report findings and flags with file paths and line numbers. Explain the
problem and its effect; state when no actionable findings were found.
