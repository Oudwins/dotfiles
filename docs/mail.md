# Mail

`modules/nixos/services/mail` runs simple-nixos-mailserver for every domain
the host's accounts use (iss and iss-dev). On the public mail host (iss,
`services.mailHosting.dns.enable`) it also:

- signs with DKIM keys from sops (`mail/dkim/<domain>` in `sops/hosts/iss.yaml`),
- serves the MTA-STS policy at `https://mta-sts.<domain>/.well-known/mta-sts.txt`,
- describes every DNS record the domains need (`services.mailHosting.dns.spec`),
  which `just dns` publishes to Cloudflare.

Domain names only come from nix-secrets soft secrets (`my.domains`), so the
spec only exists in a temporary file while `just dns` runs. Run it locally,
never in public CI: its output names the domains.

## Records

Every domain gets its MX, DKIM key (derived from the sops private key), MTA-STS
(`_mta-sts` TXT, `mta-sts` CNAME to the mail host) and TLS reporting
(`_smtp._tls`). DMARC and TLS reports go to `services.mailHosting.reportAddress`;
each other domain gets the `<domain>._report._dmarc.<report domain>` record that
lets it report there.

`services.mailHosting.domains.<domain>.records` picks how much `just dns` owns:

- `all` (default): also the SPF (`v=spf1 mx … -all`, plus `spf.include`) and
  DMARC (`dmarc.policy`, default `none`).
- `server`: only the records above. SPF and DMARC stay with whoever runs the
  domain's other senders, and are edited by hand in Cloudflare.

A record only owns what it matches: at its name and type, the records whose
content starts with its prefix (`v=spf1`, `v=DMARC1`, ...). Everything else in
the zone (site verifications, other senders' DKIM keys) is never touched.

## Commands

```sh
just dns          # what `just dns push` would change
just dns push     # publish it
just dns check    # public DNS: those records, plus every domain's SPF (allows
                  # the mail host, at most 10 lookups) and DMARC
```

`preview` and `push` read a Cloudflare token with DNS:Edit on every mail zone
from `mail-dns/cloudflare-token` in `sops/users/tmx.yaml` (`just secrets tmx`),
or from `CLOUDFLARE_API_TOKEN` if set. `check` needs no token. All three use the
locked nix-secrets unless `SECRETS` is set, like every recipe.

## Adding a domain

1. Add it to soft secrets under a neutral key: `hosts.iss.domains.<key>` (`just soft`).
2. Add its accounts in `hosts/iss`, as `"name@${d.<key>}"`. If others send for
   it too, set `services.mailHosting.domains.${d.<key>}.records = "server"`.
3. Create its DKIM key in sops:

   ```sh
   openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 | jq -Rs . \
     | nix develop ~/nix-secrets -c sops set --value-stdin \
         ~/nix-secrets/sops/hosts/iss.yaml '["mail"]["dkim"]["<domain>"]'
   ```

4. `just secrets-push`, then `just dns push`, then `just deploy iss`. DNS goes
   first: the `mta-sts.<domain>` certificate is issued over HTTP, so its name
   must already point at the mail host.

## Not in code

- DNSSEC: turn it on per zone in Cloudflare and add the DS record it shows at
  the registrar.
- Moving on from monitoring: once the reports at the report address look clean,
  set `mtaSts.mode = "enforce"` and raise `dmarc.policy` per domain.
