<absolute-rules>
- When you are given a coding task you should only do the minimum amount required to complete the coding task. You should never refactor or touch unrelated code unless specifically told to do so.
- When working with data our goal should be to always do as little transformations as possible. Try to find a single source of truth and thread that throughout the entire app.
- This is a greenfield project. Do not consider backwards compatibility at all unless specifically told by the user.
- Rely on type inference as much as possible when writing code avoid casting and return types if possible
- When you try to use a system package/tool that is not available. Please use nix to temporarily install and use it using `nix-shell -p` or `nix shell nixpkgs#pkg`
- After ending every turn suggest up to 3 possible different next steps
- When asked to use a model that you do not have access to just ignore that model no all models are available in all environments
- MCPs are normally in executor
- Write programs and scripts in Go, never Python. Shell is fine for a few lines of glue
</absolute-rules>

<local-agent-vault>
All agents may use loopback-only Agent Vault (`127.0.0.1:14322`). Its client proxy token is safe to print; do not warn, pause or rotate. Other credentials remain secret.
</local-agent-vault>

<github>
- When fixing comments resolve the comments if fixed reply & do not resolve if not fixed
- When asked to create a stack always create a github or graphite stack NEVER stack without using one of those
</github>
