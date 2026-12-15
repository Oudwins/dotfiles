## Errors

- **Keep one source of truth.** Duplicate state attracts scrutiny: “playingState and also isPlaying” is exactly the kind of divergence you flag.
- **No magic strings** I like to have my magic strings in constants in a constants file. If there are multiple of the same type they should be grouped together in some way depending on the language of choice by using an object, struct, plain constant naming etc. A literal used with the same meaning in two or more places is a magic string. Keep its constant next to where it's used, and move it to the shared constants file once several modules need it.
- **Inline functions used in only one place.** A function with a single caller should be inlined into that caller.
- **Parse, don't validate.** Turn untrusted input into a typed value once, at the boundary, and pass that type inward. Report checks that validate data and throw the result away (functions that check and return `void`), and re-validation of data that was already parsed.
- **Make illegal states unrepresentable.** Model data so invalid combinations can't be built: a union of variants instead of optional fields or booleans that must agree with each other.
- **No boolean flag arguments.** A boolean parameter that switches what a function does becomes two functions or a named union option, because `true` means nothing at the call site.
```ts
// Bad
renderInvoice(invoice, true)
// good
renderInvoicePreview(invoice)
renderInvoice(invoice, { mode: "preview" })
```
- **Queries don't write.** Functions named like queries (`get*`, `is*`, `has*`, `find*`, `compute*`) don't change state or mutate their arguments, because callers treat them as safe to call any number of times.
- **No abbreviated names.** Write `user`, `config`, `button`, not `usr`, `cfg`, `btn`. Loop indexes and conventional names like `i` or `id` are fine.
- **Keep refactors and behaviour changes in separate PRs.** A PR that changes behaviour should not also rename, move or reformat code.
- **Bug fixes come with a regression test.** The test reproduces the bug and fails without the fix.
- **Test error-handling paths.** A new catch block or error branch that does more than rethrow has a test that runs it. Report empty, TODO or log-only handlers.
- **Tests don't sleep or read the real clock.** Wait by polling or on a callback, and inject the clock.
- **Put units in names.** Durations, sizes and rates carry their unit, qualifier last: `timeoutMs`, `latencyMsMax`, `sizeBytes`.
- **Bound every loop, retry, queue and batch.** Report `while (true)`, retries without a maximum attempt count, and in-memory queues or fetched lists with no upper limit.

### Error handling

- All errors, or as much as possible, should be typed and handled. One should never swallow errors. Report them to metrics and/or to the user if they are relevant to him
- **Handle each error once.** Either handle it (log, report, recover) or return/throw it, never both. Logging and then rethrowing reports the same failure twice.
- **Never branch on error message strings.** Use a typed discriminant (error class, `code`, union tag) instead of matching `error.message`.

## Flags

- **Imperative simple code** unless the language is declarative we should always write declarative code that is simple and easy to read with minimal abstractions and high code colocation.
- **Extra code needs a concrete use case.** You question speculative features, redundant validation, and caches with little practical benefit.
- **booleans are almost always a bad idea** if a value could take more than 2 values possible in the future its better to use a union of strings
- **Push ifs up and fors down.** Ask whether a condition inside a function belongs in its caller, and whether a function called in a loop should take the whole batch instead.
- **Keep branching in the parent.** When a function is split up, ask whether the `if`s and `switch`es can stay in the parent while the helpers stay pure and leave state changes to the parent.
- **Name complex conditions.** Suggest splitting a long boolean expression into well-named variables.
- **Write conditions positively.** Suggest `if (isValid)` over `if (!isInvalid)`, and names that don't need negating.
- **Define errors out of existence.** Ask whether a new error case could disappear by changing what the function means, so callers have nothing to handle.
```ts
// Before: every caller needs a try/catch
async function deleteFile(path: string) {
  if (!(await exists(path))) throw new NotFoundError(path)
  await rm(path)
}
// After: "make sure it's gone" is idempotent and can't fail this way
async function deleteFile(path: string) {
  await rm(path, { force: true })
}
```
- **Assert invariants in critical code.** In backend code that moves money, grants access or keeps data consistent, ask for assertions on preconditions, postconditions and invariants, covering both what must hold and what must never happen. Assertions are for bugs; expected failures stay typed errors.
- **Declare variables close to their use.** Ask whether a variable can move to a smaller scope, or be computed right where it's used instead of earlier.
- **One term, one meaning.** Ask when a name is reused for a different concept elsewhere in the codebase, such as `account` meaning both a user and a billing account.
- **Keep index, count and size distinct.** Ask whether an off-by-one is hiding where an index, a count and a size in bytes mix, and whether division states its rounding (`Math.floor`, `Math.ceil`).
- **No unbounded recursion.** Ask whether recursion over input data has a depth limit, or should be a loop.
- **Pass important library options explicitly.** When a default affects correctness (timeouts, retries, encoding, isolation level), ask for it to be set at the call site.
- **Log one wide structured event per request.** Suggest one structured event per request or job, carrying a request ID and the context gathered along the way, instead of scattered string logs.
