# Rizos: physical server

- One NVMe disk: `/dev/nvme0n1` (approximately 1 TB).
- UEFI boot, 1 GiB EFI partition, remaining space ext4 root. The disk is **not
  encrypted**, so the server comes back by itself after a reboot or power outage.
- No swap partition; zram swap only.
- Wired IPv4 DHCP with a MAC-based client identity.
- SSH on **22**, with the shared root authorized-key list: `id_ed25519` and
  `id_master`.
- Root and tmx use SOPS-backed account passwords for physical-console login.
  Sudo requires the tmx password. SSH remains key-only.

Anyone holding the disk can read everything on it, including the master key at
`/etc/ssh/ssh_master_key`. That key decrypts the shared SOPS secrets **and** logs
in over SSH as root on the other servers (`id_master`). If the disk is lost or
stolen, first remove `id_master.pub` from `users/{root,tmx}/keys/` and deploy every
host, then replace the key and rotate the secrets it decrypts.

User definitions come from the existing `hosts/common/users/tmx` and
`hosts/common/users/root` modules, with passwords in `secrets/rizos.yaml`.

## Before installation

**Installation erases all of `/dev/nvme0n1`. Back up anything on it first.**

1. Boot a NixOS installer USB in **UEFI mode**, connect Ethernet, and run
   `sudo passwd` to set a temporary installer root password. Confirm the disk
   with `lsblk -o NAME,SIZE,MODEL,SERIAL` and get the LAN IP with `ip -4 addr`.
   Verify `/sys/firmware/efi` exists. This bootstrap assumes x86_64 hardware.
2. Reserve an IPv4 address for the Ethernet MAC in your router.

## Account passwords and SOPS

Before building or installing, create `secrets/rizos.yaml`. Generate password
hashes for root and tmx interactively (run once per account):

```bash
nix shell nixpkgs#whois -c mkpasswd -m yescrypt
nix develop -c sops secrets/rizos.yaml
```

In the SOPS editor, use this structure with the generated hashes:

```yaml
users:
  root:
    hashed_password: <root password hash>
  tmx:
    hashed_password: <tmx password hash>
```

Save the file encrypted; do not commit plaintext passwords or hashes. The SOPS
creation rule grants access to the existing users and main master key. The
installation copies that existing private master key to
`/etc/ssh/ssh_master_key`, matching the other servers' SOPS setup.

## Install from this repository

```bash
just bootstrap vps rizos root@<LAN-IP>
```

`nixos-anywhere` generates `hosts/rizos/hardware-configuration.nix` before
building/installing the system. Review and commit the generated file afterwards.
For later updates, run `just deploy rizos`; do **not** rerun the installation
command.

**Don't deploy until the disk is decrypted, or it won't boot:** follow
https://github.com/Oudwins/dotfiles/pull/136, then delete this note.

## Coding agents

Rizos runs `roles/agents.nix` (LLM proxy, Executor, Agent Vault, agent CLIs)
plus a T3 Code server. nginx serves the proxy, Executor and T3 Code at
`llmproxy.r.<domain>`, `executor.r.<domain>` and `t3.r.<domain>` on the tailnet
interface only. nixos uses the proxy and Executor from here.

Agents here and on nixos publish HTML and other files with `artifact publish`
(the `artifacts` skill). They go to a RustFS bucket and are served at
`artifacts.r.<domain>`, also tailnet-only. Each file is deleted 180 days after
its last upload (`services.artifacts.expireDays`), so republishing an artifact
keeps it. The CLI holds no credentials: it uploads through Agent Vault's router,
which adds the upload server's token and forwards to the site's `/_upload/`
(`modules/nixos/services/artifacts`). Another machine publishes here with
`agents.artifacts.address`, as nixos does. The module reads all its secrets
(RustFS root credentials, the upload server's S3 key and the upload token) from
nix-secrets `sops/shared/artifacts.yaml`, so the host passes none. Test it
with `nix build -L --impure --expr 'import ./tests/artifacts.nix { }'`.

tmx's home-manager secrets are decrypted with a dedicated age key,
`users/tmx/age_key` in `sops/hosts/rizos.yaml`, which is a recipient of
`sops/users/tmx.yaml` and `sops/shared/cli-proxy-api-personal.yaml`.

After the first deploy (or a reinstall):

1. Point a Cloudflare DNS record for `*.r.<domain>` at rizos's tailnet IP.
2. On boot and each `just deploy rizos`, `dotfiles-bootstrap` clones this repo
   to `~/dotfiles` if missing or runs `git pull --ff-only` on the current branch.
   It then runs `./updateSymlinks.sh --no-folding`. If the pull fails, it logs a
   warning and restows the existing checkout (`journalctl -u dotfiles-bootstrap`).
3. Log the proxy's OAuth providers in again (`sudo cli-proxy-api -claude-login`
   and so on), or copy `/var/lib/cli-proxy-api/auth` from the old machine.
4. Pair T3 Code: `t3 auth pairing create --base-url https://t3.r.<domain>` and
   open the printed link, or add the URL and code in the desktop app.
