What the user experiences. Implementation rules for frontend code live in [Frontend](frontend.md).

## Errors

- **Loading state for every async action.** Every action that makes an API call or heavy computation shows a loading state, and its trigger is disabled while pending so a double click can't submit twice.
- **Optimistic updates roll back on failure.**
- **Every async state is handled.** Every async result renders loading, success, empty, error and partial or stale data; none renders blank or crashes.
- **Errors say what failed and what to do next.** Never show stack traces or internals.
- **Destructive actions ask for confirmation or offer undo.**
- **Keyboard access.** Every control works from the keyboard with a visible focus ring, focus moves sensibly after dialogs and route changes, inputs have labels and icons have accessible names.
- **Async results are announced.** Use `aria-busy` and `aria-live` so loading and results aren't only visual.

## Flags

- **Progress for slow operations.** Operations over about 2 s show progress or a stage, and long ones can be cancelled. Initial loads show skeletons, not blank screens or layout shift.
- **Offer retry where it makes sense.**
- **Flows survive navigation.** Refresh, back and forward mid-flow work, deep links work, and unsaved changes are guarded.
- **Responsive layout.** No horizontal scroll, overlap or clipped text from 320 px to 1440 px viewport width; touch targets are at least 1.5rem (24 px), aiming for 2.75rem (44 px); hover-only actions have a touch alternative.
- **Zoom, dark mode and reduced motion.** The layout holds at 200% zoom, in dark mode and with reduced motion.
