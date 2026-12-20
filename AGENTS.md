## What is this repo
This repo contains dotfiles for user and the Nix configuration of every machine
they run (workstations `nixos` and `macos`, and the servers). It is public;
secrets live in the private `Oudwins/nix-secrets` flake (checked out at
`~/nix-secrets`) UNDER NO CIRCUSTANCES ARE YOU TO EVER READ A DECRYPTED SECRET FROM THESE FILES, IF YOU EVER DO SO BY ACCIDENT YOU MUST NOTIFY ME IMMEDIATELY SO I CAN ROTATE THE SECRET.

Breakdown of key directories:
```bash
# the flake; hosts are listed here via mkHost / mkDarwinHost (lib/hosts.nix)
flake.nix lib/
# one folder per machine, plus home.nix declaring that host's home-manager users
hosts/<name>/
# accounts, SSH public keys and home-manager entry per user
users/<name>/
# import bundles a host opts into (workstation, agents, server, hetzner, local-vm)
roles/
# shared (nixos+darwin), nixos/{core,desktop,services,hardware}, darwin, home/{common,linux,darwin}
modules/
# plain-file dotfiles, Stow-linked recursively: home-files/tmx/.config -> ~/.config
home-files/tmx/*
# automatic skills and manually invoked commands, linked into ~/.agents/skills
# and ~/.claude/skills by updateSymlinks.sh
agents/{skills,commands}/*
# architecture rules checked by `just lint` (ast-grep), explained in docs/lint.md
sgconfig.yml lint/{rules,rule-tests}/
# everyday commands: switch, deploy, build, bootstrap, secrets, update, check, lint
justfile
```

## Configuration management

- Nix configuration lives at the repo root (`flake.nix`, `hosts/`, `modules/`,
  …) and primarily manages packages and services. Modules are imported
  explicitly; importing a module enables it.
- Per-host values are typed `my.*` options (`modules/shared/my.nix`).
  Private values (domain, email, deploy addresses) come from nix-secrets
  `soft/default.nix` and are applied automatically; a host overrides with a plain
  assignment. Never hardcode private values in this public repo. Domains a host
  serves (websites, mail) go in soft secrets as `my.domains.<neutral key>` and
  are used as `"postmaster@${config.my.domains.main}"`; the key must not reveal
  the domain.
- Only add a `my.*` option when no NixOS/home-manager option already exists for
  it. Per-device settings that have one (`time.timeZone`, `i18n.*`,
  `services.openssh.ports`, …) are set directly in `hosts/<name>/`, and modules
  read them from there (e.g. `default = config.time.timeZone`).
- Sops secrets live in nix-secrets under `sops/{hosts,users,shared}/`. Reference
  them through `configLib.secretFile "sops/…"`.
- Keep the usual layout for agent tooling too: packages in `pkgs/`, services
  and modules under `modules/`. `roles/agents.nix` imports and wires them;
  a host that wants agents imports that role and sets its options there.
- Don't restate values Nix already derives.
- To swap a package for a different build (another nixpkgs rev, a patched
  version), override it in `overlays/` (`modifications`) so modules keep using
  plain `pkgs.<name>` and the option defaults. Pin another nixpkgs rev as its
  own flake input with a comment saying why and when to unpin. Prefer pinning a
  rev cache.nixos.org has built over `permittedInsecurePackages`: Hydra doesn't
  cache insecure packages, so permitting one means compiling it from source.
- Most application settings are **not managed by Nix**. Store them under
  `home-files/tmx/` using the same relative path they should have in the user's
  home directory. For example, `home-files/tmx/.config/app/config.yaml` becomes
  `~/.config/app/config.yaml`.
- GNU Stow creates symlinks from the home directory to these files; it does not
  move or copy them. Run `./updateSymlinks.sh` from this repository to apply them.
  The script restows `home-files/tmx` and links every agent entry.
- Agent skills and commands are an exception to the `home-files/` source layout:
  store them in `agents/skills/<name>/` and `agents/commands/<name>/`,
  respectively. Both use `SKILL.md`; a command also needs an
  `agents/openai.yaml`. Keep directory names and skill names identical and
  unique across both folders.
  A skill only some hosts should have (because it needs a tool only they
  install) goes in `agents/nix-skills/<name>/` instead, which updateSymlinks.sh
  skips; the module that installs the tool links it with `home.file`.
- Keep mutable settings in the Stow-managed files rather than generating them
  with Nix/Home Manager, unless that application's configuration is explicitly
  Nix-managed already. Do not manage the same path with both Stow and Nix.
- Files containing credentials should remain Git-ignored. Track a starter template
  instead, keeping the actual settings file local and ignored. Keep generated
  OAuth credentials outside the Stow tree.
- Paths to files in this repo inside configs use `$HOME/dotfiles/...` style
  absolute paths rather than relative ones.
- `just lint` enforces the rules a linter can check, which are not repeated
  here; `docs/lint.md` lists them with examples. Run `just fmt` then
  `just lint` after changing Nix files, agent entries or shell scripts. A file in a check's baseline already
  fails it: fix the file and remove the entry, never add one.
