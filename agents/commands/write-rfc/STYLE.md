# Style

## Prose

- Short sentences, active voice, specific nouns. "We will…" for decisions.
- Cut anything that doesn't change a reviewer's judgement: preambles, recaps,
  "it's worth noting", lists of obvious benefits.
- Define each term once and use it the same way throughout.
- Prefer full sentences to fragmentary bullets for reasoning. Use bullets and
  tables for lists of parallel items.

## Citations

Cite every fact the RFC relies on, inline, next to the claim.

- Code: a link to the file and line. Use a permalink at a commit that is on
  the remote, otherwise `path/to/file.ts:42`.
- Web: a link to the page that says it, not a search result. When the wording
  matters, quote the sentence.
- People: name them, e.g. "per Sam (payments)".
- Anything unverified starts with "Assumption:". Never present a guess as a
  fact.

## Visuals

Use a visual whenever it explains something faster than prose. Never add one
for decoration.

- Prefer mockups to images. Build mockups of new or changed UI in HTML and
  CSS, using real labels and realistic data.
- Draw diagrams in inline SVG or HTML and CSS, with no libraries. Give SVGs a
  `viewBox` and `width: 100%`, and check that no text overflows its box.
- Use screenshots only when a mockup can't show it, such as how existing UI
  looks today. Give every image alt text.
- Give each concept one colour, declare it once as a CSS variable with a dark
  variant, and use it in every diagram and mockup. Readers learn it once.
- Colour SVG through CSS classes or `currentColor`, never fixed hex values,
  so diagrams follow light and dark mode.
- Put a caption under every visual saying what to notice, e.g. "The rewrite
  step is the only new code."

| To show | Use |
|---|---|
| What changes in the system | A before/after diagram of the system and its neighbours |
| A request or event moving between services | A sequence diagram |
| Something with a lifecycle | A state diagram |
| New or changed stored data | A data model diagram and one concrete example document |
| New or changed UI | An HTML/CSS mockup |
| How the alternatives compare | A table: options as columns, criteria as rows |
| Rollout or migration steps | A step flow |
