# Sections

## Core

**Problem, goals, deferred and non-goals.** Who has the problem and what it
costs them today. Goals describe the outcome ("fewer failed deploys"), not the
implementation ("add Kubernetes"). Deferred lists what comes later and must not
be blocked by this design. Non-goals are plausible goals left out on purpose.

**Context.** Only what a reviewer needs to judge the proposal: how the
relevant part of the system works today and the constraints it imposes.
Claims about how the system works are checked against the code and cite it;
other claims cite docs or a person. Visual, when one helps: a diagram or
screenshot of the current system.

**Proposal.** The recommended design and why it meets the goals. Describe
behaviour and boundaries before internals. Walk through one normal case and
one failure case. Show schemas, APIs or code only when they explain a
trade-off. Visual, when one helps: a before/after diagram, a sequence or
state diagram, or a mockup.

**Alternatives.** Each real option, including doing nothing: a few lines on
what it is and why it lost. Visual, when there are three or more: a
comparison table with options as columns and the criteria that decided it as
rows.

**Drawbacks and risks.** What this design costs and what could go wrong,
each with how you would notice and what you would do. Answer "why should we
not do this?" honestly.

## Optional

Add one only when its rule applies. Omit the rest; never write "N/A".

| Section | Include when | It answers |
|---|---|---|
| User experience | Users see or do something new | What they see and do, step by step. Use mockups. |
| Data model | Stored data is added or changes shape | Entities, relations, indexes, with a diagram and one concrete example document. |
| API | An endpoint, event or contract is added or changes | Request and response examples, errors, versioning. |
| Architecture | Components are added or responsibilities move between them | Which component owns what. Use a component diagram. |
| Operations & rollout | Shipping needs a flag, an order of steps or staged exposure | How it reaches users safely and who runs it. |
| Rollback strategy | The change reaches production | What signal triggers a rollback, the steps, how long it takes, and what can't be undone (data written, messages sent, clients upgraded). |
| Migration | Existing data or users must move | How they move, whether it can be paused, and how you check it worked. |
| Security & privacy | A new trust boundary, auth change, personal data or third party | What is exposed, to whom, and how it is protected. |
| Observability | It adds new ways to fail | How you'll know it works and how you'll know it broke. |
| Cost | Infrastructure spend, vendor bills or ongoing team time change noticeably | The estimate and what it's based on. |
| Prior art | Someone inside or outside the company solved something similar | What you take from it and what you avoid, with links. |
| Questions for reviewers | Only when the user asks for it | The specific questions you want reviewers to answer. |
