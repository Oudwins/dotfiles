---
name: write-rfc
description: Write an RFC with the user. Research the code and the web, ask one question at a time with a recommended answer, keep a decision log, and publish the RFC as an artifact.
disable-model-invocation: true
argument-hint: "What the RFC is about, and a format if not an artifact"
---

# Write RFC

An RFC gets colleagues to a decision. Its content is the trade-offs: why this
design fits the goals and what it costs, not a manual for writing the code.

## Workflow

1. **Research.** Read the code the RFC touches and any docs, ADRs or earlier
   RFCs about it. Search the web whenever the decision depends on something
   outside the repo: prior art, library and vendor docs, known pitfalls. Keep
   the source of every fact you'll use (see [STYLE.md](STYLE.md)).
2. **Clarify.** Ask one question at a time. Give the options, your
   recommended answer and why. Don't ask what the code or docs answer; look it
   up. Cover the problem and who has it, what success looks like, constraints,
   what is deferred or out of scope, who decides, the review deadline and what
   kind of review the user wants.
3. **Record.** A decision is any answer the RFC relies on, from the problem
   framing to design choices. Owner, decider and deadline go in the header
   instead. After the first decision, write the [decision log](#decision-log)
   on its own in the [output](#output) format and give the user its URL or
   file path. Update it there after each decision or small batch.
4. **Draft.** Once the problem, goals and proposal are clear enough to
   review, write the RFC around the log in that same artifact or file. Don't
   wait for every detail.
5. **Iterate.** Keep asking and recording as the user and reviewers respond.
   A new decision updates every section it touches, not just the log.

The RFC is a living document until its state is Shipped. After that the only
edit allowed is setting its state to Superseded with a link to the RFC that
replaces it.

## Output

Publish an HTML artifact with the `publish-artifact` skill unless the user
asked for another format. If that skill isn't installed, write Markdown and
say so.

- Republish to the same artifact so reviewers keep one URL. Where the
  artifact supports comments, read them before each round.
- Support light and dark mode: `color-scheme: light dark`, every colour a CSS
  variable, with a `prefers-color-scheme: dark` override. That includes
  diagram colours. Check both modes before publishing when you can.
- No external scripts or fonts. Add a contents list past five sections.

## Structure

Core sections, in this order. [SECTIONS.md](SECTIONS.md) says what each must
answer and lists the optional sections.

1. **Header.** Title. TL;DR: one or two sentences of problem, one or two of
   proposal. Status: state (Draft, In review, Accepted, Shipped, Superseded),
   owner, decider, review deadline, the review wanted (e.g. "First draft:
   does the approach hold up?") and the services affected. State starts at
   Draft; leave out any other field the user hasn't given.
2. **Problem, goals, deferred and non-goals**
3. **Context**
4. **Proposal**
5. **Alternatives**, including doing nothing
6. **Drawbacks and risks**
7. **Optional sections**, only when their rule in SECTIONS.md applies
8. **Decision log**

Never add a timeline or milestones section. Ask the user open questions
directly; they go in the RFC only when the user wants to ask reviewers.

## Decision log

The last section. Entries are numbered in order, never renumbered or deleted.

```
D3  Retry queue lives in Postgres.
    Why: volume under 50/s; one less system to run.
    Rejected: Redis stream, SQS.
    Source: db/schema.sql:212, author.
```

Source is where the answer came from: the author, a named reviewer, a code
location or a link. When a decision changes, strike the old entry through
(`<del>` in HTML, `~~` in Markdown) and add "Superseded by D7: reason" after
it, not struck. Then add D7 and update every section that relied on D3.

## Principles

- Lead with one recommendation. The alternatives are real options with honest
  drawbacks, not strawmen.
- Non-goals are plausible goals you chose not to pursue ("ACID compliance"),
  not negated goals ("shouldn't crash").
- Never invent numbers, SLAs, deadlines, owners or a colleague's position.
  Ask, or leave it out.
- Leave out side details that would start a debate unrelated to the decision.
- A reviewer who stops after the TL;DR knows what is proposed and why.
- Follow [STYLE.md](STYLE.md) for prose, citations and visuals.
