# Tailnet settings

Each machine's Tailscale settings (auth key, exit node, SSH) are set by
`modules/nixos/core/tailscale.nix`. This page covers the tailnet-wide ones,
which live in `infra/tailscale/`. Edit them there, not in the admin console;
`just tailnet push` replaces whatever the console holds.

```bash
just tailnet        # diff infra/tailscale/ against the tailnet, validating a changed policy
just tailnet push   # the same, then apply what differs
```

## ACL policy

`infra/tailscale/policy.hujson` is the tailnet's policy file: grants, SSH
rules, tag owners, auto approvers, node attributes and any `tests`. When it
differs from the tailnet's policy it is validated first, which runs its
`tests`, so a push that breaks one is refused. The policy is public: refer to
people by autogroups or groups whose members don't name anyone, never by
email.

## DNS

`infra/tailscale/dns.json` holds the body of each DNS endpoint
(`/tailnet/-/dns/<key>`) as the API returns and accepts it: global
nameservers, MagicDNS, search paths and split DNS.

## Exit nodes

`autoApprovers` approves every exit node a tailnet member (or `tag:personal`
device) advertises, so which machines are exit nodes is decided where they
advertise: `my.tailscale.exitNode.enable` on NixOS hosts, off by default, and
the device's own settings elsewhere (the GL.iNet travel router). This trusts every
full member of the tailnet to add an exit node.

## Credentials

`just tailnet` uses a Tailscale OAuth client with write access to Policy File
and DNS, from `tailscale-acl/oauth-client-id` and
`tailscale-acl/oauth-client-secret` in `sops/users/tmx.yaml`
(`just secrets tmx`). Like `just dns`, it reads `~/nix-secrets` (or
`SECRETS`), not the locked revision.

## Set by hand in the admin console

These rarely change, so they stay manual:

- **Device IPs:** reserved per machine under Machines → Edit Tailscale IP.
- **Subnet routes:** approved per machine under Machines → Edit route
  settings (the travel router's `192.168.18.0/24`).
