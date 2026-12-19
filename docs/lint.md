# Lint

`just lint` checks the repo's architecture rules, formatting, dead code and
shell scripts. CI runs it on pushes to master and on every pull request
(`.github/workflows/lint.yml`). It needs no secrets.

| Tool | Checks | Configuration |
| --- | --- | --- |
| [ast-grep](https://ast-grep.github.io) | The architecture rules below | `sgconfig.yml`, `lint/rules/`, `lint/rule-tests/` |
| [statix](https://github.com/oppiliappan/statix) | Nix anti-patterns | `statix.toml` |
| [nixfmt](https://github.com/NixOS/nixfmt) | Nix formatting; `just fmt` fixes it, and nvim formats with the same nixfmt on save | `treefmt.toml` |
| [deadnix](https://github.com/astro/deadnix) | Unused Nix bindings and arguments | `treefmt.toml` |
| [shellcheck](https://www.shellcheck.net) | Every tracked `*.sh` | `treefmt.toml` |

## Baselines

Files that already failed a check when it was added are listed in that check's
baseline: `ignores` in a rule file, `ignore` in `statix.toml`, `excludes` in
`treefmt.toml`. A baseline exempts the whole file from that one check. Fix the
file, then remove its entry. Never add an entry.

A single deliberate exception goes on the line above the code instead:

```nix
# ast-grep-ignore: module-imports-upward
```

## Architecture rules

Each rule is one file in `lint/rules/`, with test cases like the examples here
in `lint/rule-tests/`. `just lint` runs those tests first.

### module-reads-host-sops-file

A module may declare the secrets it needs. Left without a `sopsFile`, a secret
is read from the sops file of whichever host imports the module; a secret every
host shares comes from a `sops/shared/` file. A module never names one host's
or user's file, which would tie it to that machine.

```nix
# Bad: modules/nixos/services/memos/default.nix
sops.secrets."memos/env_file".sopsFile = configLib.secretFile "sops/hosts/faker.yaml";

# Good: read from the importing host's own file
sops.secrets."memos/env_file" = { };

# Good: the same secret on every host
sops.secrets."tailscale/auth_key".sopsFile = configLib.secretFile "sops/shared/common.yaml";
```

### secret-name-from-option

A module declares a secret under a fixed name. It does not take a sops secret
name as an option and build the declaration from it; if the caller should
choose the secret, the option is a file path.

```nix
# Bad
sops.secrets.${config.services.memos.secretName} = { };

# Good: a fixed name
sops.secrets."memos/env_file" = { };

# Good: the caller passes a path
options.services.memos.environmentFile = lib.mkOption { type = lib.types.path; };
```

### secrets-input-outside-lib

Only `lib/` and `flake.nix` touch `inputs.secrets`. Anything else goes through
`configLib.secretFile`, which copies one file into the store instead of the
whole secrets repo.

```nix
# Bad
sops.defaultSopsFile = "${inputs.secrets}/sops/hosts/rizos.yaml";

# Good
sops.defaultSopsFile = configLib.secretFile "sops/hosts/rizos.yaml";
```

### my-option-outside-my-nix

`my.*` options are declared in `modules/shared/my.nix`. A module's own options
go under `services.<name>` or `programs.<name>`. Setting a `my.*` value is fine
anywhere.

```nix
# Bad: modules/nixos/services/memos/default.nix
options.my.memos.environmentFile = lib.mkOption { type = lib.types.path; };

# Good
options.services.memos.environmentFile = lib.mkOption { type = lib.types.path; };
```

### module-imports-upward

Hosts import roles, users and modules. A module never imports from `hosts/`,
`roles/` or `users/`.

```nix
# Bad: modules/nixos/core/server-base/default.nix
imports = [ ../../../users/tmx/server.nix ];
imports = [ (configLib.relativeToRoot "roles/server") ];

# Good: the host imports both
imports = [
  (configLib.relativeToRoot "modules/nixos/core/server-base")
  (configLib.relativeToRoot "users/tmx/server.nix")
];
```

### agent-module-outside-agents-role

`roles/agents.nix` is the only file that imports the agent modules:
`modules/shared/cli-proxy-api` and `executor`, `agent-vault`,
`pr-review-server`, `npm-global` and `t3code` under `modules/home/common/`.
The exception is `modules/nixos/services/executor`, which runs the executor
module on a server as its own account.

```nix
# Bad: hosts/rizos/home.nix
imports = [ ../../modules/home/common/executor ];

# Good: hosts/rizos/default.nix
imports = [ (configLib.relativeToRoot "roles/agents.nix") ];
```

### home-identity-set

home-manager derives `home.username` and `home.homeDirectory` from
`users.users.<name>`.

```nix
# Bad
home.username = "tmx";
home.homeDirectory = "/home/tmx";

# Good: set neither; read them where needed
home.file.".foo".text = config.home.homeDirectory;
```

### command-is-model-invocable

Every `agents/commands/<name>/SKILL.md` disables model invocation. An entry the
model may pick up on its own belongs in `agents/skills/`.

```markdown
<!-- Bad -->
---
name: commit
description: Create focused git commits.
---

<!-- Good -->
---
name: commit
description: Create focused git commits.
disable-model-invocation: true
---
```

### command-allows-implicit-invocation

Every `agents/commands/<name>/agents/openai.yaml` says the same for Codex.

```yaml
# Bad
policy:
  allow_implicit_invocation: true

# Good
policy:
  allow_implicit_invocation: false
```

## Not checked

These rules have no linter and still rely on review:

- No private value (domain, email, address) in a tracked file.
- No path managed by both Stow and Nix.
- A `my.*` option only where no NixOS or home-manager option exists.
- A package swapped for another build in `overlays/`, not in a module.
- Agent entry names matching their directory. `updateSymlinks.sh` does reject
  a name used in both `agents/skills` and `agents/commands`.

The architecture rules match syntax. They miss a secret, option or import that
is built dynamically.
