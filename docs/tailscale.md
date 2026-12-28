# Tailnet settings

Each machine's Tailscale settings (auth key, exit node, SSH) are set by
`modules/nixos/core/tailscale.nix`. This page covers the tailnet-wide ones.

## ACL policy

`infra/tailscale/policy.hujson` is the tailnet's policy file: grants, SSH
rules, tag owners, node attributes and any `tests`. Edit it here, not in the
admin console; `just tailnet push` replaces whatever the console holds.

```bash
just tailnet        # diff the file against the tailnet's policy, then validate it
just tailnet push   # the same, then apply it
```

When the file differs from the tailnet's policy, it is validated first, which
runs the policy's `tests`, so a push that breaks one is refused.
The policy is public: refer to people by autogroups or groups whose members
don't name anyone, never by email.

Both commands use a Tailscale OAuth client with the Policy File scope, from
`tailscale-acl/oauth-client-id` and `tailscale-acl/oauth-client-secret` in
`sops/users/tmx.yaml` (`just secrets tmx`). Like `just dns`, they read
`~/nix-secrets` (or `SECRETS`), not the locked revision.

## Set by hand in the admin console

These rarely change, so they stay manual:

- **DNS:** MagicDNS on, with Cloudflare's resolvers (`1.1.1.1`, `1.0.0.1`,
  `2606:4700:4700::1111`, `2606:4700:4700::1001`) as global nameservers.
- **Device IPs:** reserved per machine under Machines → Edit Tailscale IP.
- **Exit nodes and subnet routes:** approved per machine under Machines →
  Edit route settings. Adding `autoApprovers` to the policy would move this
  into the file.
