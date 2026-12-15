## Errors

- **Avoid `useEffect`.** Use as few effects as possible; derive values during render and do work in event handlers instead.
- **Use absence instead of hide flags.** Don't render a component and hide it with a flag; leave it out of the tree.
- **Pass inputs directly to operations.** Prefer `sendMessage(text)` over requiring `setMessage(text)` followed by `sendMessage()`.
- **Render components as `<Component />`.** Never call render functions defined inside other components; a component defined inside another is a new type on every render, so its state and DOM reset.
- **Reset state with a `key`, not an effect.** When a component's state should start over because a prop changed, render it with `key={userId}` instead of clearing state in an effect.
- **Effects that fetch need cleanup.** An effect that fetches must abort or ignore stale responses in its cleanup, otherwise a slow earlier response can overwrite a newer one.

### use state

- **It isn't state if** it comes from props, never changes, can be computed from other props or state, or its setter is only called inside an effect. Compute it during render or remove it.
- **Store IDs, not copies.** Keep `selectedId` and look the item up during render instead of keeping a copy of an object from a list, which goes stale when the list updates.
- **Don't keep the current time in state.** Every tick re-renders the component.
- **Make control flow direct.** Prefer updating state in the event handler over effects reacting to intermediate state.

## Flags

- **Don't copy props into state.** Ask whether state initialised from a prop should follow later changes to it; the copy ignores them. Fine when the prop is only an initial value (`initialX`).
- **Don't set styles through state.** Using state to set style properties is generally bad unless it reacts to user input. Set the values directly.
- **State changes come from user input.** Setting state should almost always be because the user did something, such as a click.
- **Avoid prop drilling.** Ask about props passed down through several components that don't use them.
