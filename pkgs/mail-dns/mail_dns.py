"""Publish and check the mail DNS records a NixOS mail host describes.

The spec is `services.mailHosting.dns.spec` (modules/nixos/services/mail), as
JSON. Each record owns only the records at its name and type whose content
starts with its `match` prefix, so the zone's other records (site
verifications, other senders' DKIM, ...) are never touched.

  mail-dns preview SPEC   show what push would change (Cloudflare API)
  mail-dns push SPEC      apply those changes
  mail-dns check SPEC     check public DNS: the records, and every domain's
                          SPF and DMARC, including ones edited by hand
"""

import argparse
import base64
import ipaddress
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.cloudflare.com/client/v4"
DOH = "https://cloudflare-dns.com/dns-query"
SPF_LOOKUP_LIMIT = 10


# Records


def txt_value(content):
    """TXT data as one string: DNS and Cloudflare quote it, maybe in chunks."""
    content = content.strip()
    if not content.startswith('"'):
        return content
    chunks = re.findall(r'"((?:[^"\\]|\\.)*)"', content)
    return "".join(re.sub(r"\\(.)", r"\1", chunk) for chunk in chunks)


def txt_content(value):
    """TXT data for Cloudflare: quoted strings of at most 255 characters."""
    return " ".join(f'"{value[i:i + 255]}"' for i in range(0, len(value), 255))


def value(record):
    """A record's data, comparable between the spec, Cloudflare and DNS."""
    if record["type"] == "TXT":
        return txt_value(record["content"])
    return record["content"].rstrip(".").lower()


def owns(want, record):
    return (
        record["name"] == want["name"]
        and record["type"] == want["type"]
        and value(record).startswith(want["match"])
    )


def same(want, record):
    return value(record) == value(want) and record.get("priority") == want.get("priority")


def plan(desired, existing):
    """The changes that make `existing` hold `desired`, touching only owned records.

    Returns ("create", want), ("update", record, want) and ("delete", record)
    tuples. A second owned record (two SPF records, say) is deleted.
    """
    changes = []
    for want in desired:
        owned = [record for record in existing if owns(want, record)]
        matching = [record for record in owned if same(want, record)]
        keep = (matching or owned or [None])[0]
        if keep is None:
            changes.append(("create", want))
        elif not matching:
            changes.append(("update", keep, want))
        changes += [("delete", record) for record in owned if record is not keep]
    return changes


def describe(change):
    def show(record):
        priority = f"{record['priority']} " if record.get("priority") is not None else ""
        return f"{record['type']} {record['name']} {priority}{value(record)}"

    if change[0] == "create":
        return f"+ create {show(change[1])}"
    if change[0] == "update":
        return f"~ update {show(change[1])}\n           -> {value(change[2])}"
    return f"- delete {show(change[1])}"


def resolve_dkim(records):
    """Fill in each DKIM record's public key, derived from its sops private key."""
    for record in records:
        if "dkim" not in record:
            continue
        source = record["dkim"]
        path = "".join(f'["{part}"]' for part in source["key"].split("/"))
        private = subprocess.run(
            ["sops", "--decrypt", "--extract", path, source["sopsFile"]],
            check=True,
            capture_output=True,
        ).stdout
        public = subprocess.run(
            ["openssl", "pkey", "-pubout", "-outform", "DER"],
            input=private,
            check=True,
            capture_output=True,
        ).stdout
        record["content"] = "v=DKIM1; k=rsa; p=" + base64.b64encode(public).decode()
    return records


# Cloudflare


class Cloudflare:
    def __init__(self, token):
        self.token = token

    def call(self, method, path, body=None):
        request = urllib.request.Request(
            API + path,
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={
                "Authorization": f"Bearer {self.token}",
                "Content-Type": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(request) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            sys.exit(f"Cloudflare {method} {path}: {error.code} {error.read().decode()}")

    def pages(self, path):
        page = 1
        while True:
            separator = "&" if "?" in path else "?"
            result = self.call("GET", f"{path}{separator}per_page=100&page={page}")
            yield from result["result"]
            if page >= result["result_info"]["total_pages"]:
                return
            page += 1

    def zones(self):
        return {zone["name"]: zone["id"] for zone in self.pages("/zones")}

    def records(self, zone_id):
        return [
            {key: record.get(key) for key in ("id", "name", "type", "content", "priority")}
            for record in self.pages(f"/zones/{zone_id}/dns_records")
        ]

    def apply(self, zone_id, change):
        def body(want):
            content = txt_content(value(want)) if want["type"] == "TXT" else want["content"]
            data = {"type": want["type"], "name": want["name"], "content": content}
            if want.get("priority") is not None:
                data["priority"] = want["priority"]
            return data

        records = f"/zones/{zone_id}/dns_records"
        if change[0] == "create":
            self.call("POST", records, body(change[1]) | {"ttl": 1, "proxied": False})
        elif change[0] == "update":
            self.call("PATCH", f"{records}/{change[1]['id']}", body(change[2]))
        else:
            self.call("DELETE", f"{records}/{change[1]['id']}")


def zone_of(name, zones):
    """The longest zone name `name` sits in."""
    candidates = [zone for zone in zones if name == zone or name.endswith("." + zone)]
    return max(candidates, key=len, default=None)


def sync(spec, apply):
    token = os.environ.get("CLOUDFLARE_API_TOKEN")
    if not token:
        sys.exit("CLOUDFLARE_API_TOKEN is not set.")
    cloudflare = Cloudflare(token)
    zones = cloudflare.zones()
    by_zone = {}
    for record in resolve_dkim(spec["records"]):
        zone = zone_of(record["name"], zones)
        if zone is None:
            sys.exit(f"No zone the token can reach holds {record['name']}.")
        by_zone.setdefault(zone, []).append(record)

    total = 0
    for zone, desired in sorted(by_zone.items()):
        changes = plan(desired, cloudflare.records(zones[zone]))
        total += len(changes)
        for change in changes:
            print(f"{zone}: {describe(change)}")
            if apply:
                cloudflare.apply(zones[zone], change)
    if total == 0:
        print("Every record is up to date.")
    elif not apply:
        print(f"{total} change(s). Run `just dns push` to apply them.")


# Public DNS checks


def doh(name, rtype):
    query = urllib.parse.urlencode({"name": name, "type": rtype})
    request = urllib.request.Request(
        f"{DOH}?{query}", headers={"Accept": "application/dns-json"}
    )
    with urllib.request.urlopen(request) as response:
        answers = json.load(response).get("Answer", [])
    code = {"A": 1, "CNAME": 5, "MX": 15, "TXT": 16}[rtype]
    return [answer["data"] for answer in answers if answer["type"] == code]


def spf_record(domain, resolve):
    found = [txt_value(data) for data in resolve(domain, "TXT")]
    return [record for record in found if record.lower().startswith("v=spf1 ")]


def spf_terms(record):
    return record.split()[1:]


def spf_lookups(domain, resolve):
    """How many DNS lookups evaluating `domain`'s SPF can cost (limit: 10)."""
    records = spf_record(domain, resolve)
    if len(records) != 1:
        return 0
    count = 0
    for term in spf_terms(records[0]):
        mechanism = term.lstrip("+-~?").lower()
        if mechanism.startswith(("include:", "redirect=")):
            count += 1 + spf_lookups(re.split("[:=]", term, maxsplit=1)[1], resolve)
        elif re.match(r"(a|mx|ptr|exists)([:/]|$)", mechanism):
            count += 1
    return count


class SpfError(Exception):
    """A permerror: receivers fail SPF outright instead of evaluating on."""


def spf_passes(domain, ip, resolve):
    """Whether `domain`'s SPF gives `ip` a pass."""
    records = spf_record(domain, resolve)
    if len(records) != 1:
        raise SpfError(f"{domain} has {len(records)} SPF records, want one")
    address = ipaddress.ip_address(ip)
    redirect = None
    for term in spf_terms(records[0]):
        qualifier = term[0] if term[0] in "+-~?" else "+"
        # kind[:target or =target][/prefix], e.g. ip4:192.0.2.0/24, mx, a:host/24
        parsed = re.fullmatch(r"([a-z0-9]+)(?:[:=]([^/]*))?(?:/(\d+))?(?://\d+)?", term.lstrip("+-~?"), re.I)
        if not parsed:
            continue
        kind, target, prefix = parsed[1].lower(), parsed[2] or domain, parsed[3]
        if kind == "redirect":
            redirect = target
            continue
        if kind == "all":
            matched = True
        elif kind == "ip4":
            matched = address in ipaddress.ip_network(f"{target}/{prefix or 32}", strict=False)
        elif kind == "include":
            matched = spf_passes(target, ip, resolve)
        elif kind in ("a", "mx"):
            hosts = [target] if kind == "a" else [data.split()[-1].rstrip(".") for data in resolve(target, "MX")]
            networks = [ipaddress.ip_network(f"{a}/{prefix or 32}", strict=False) for host in hosts for a in resolve(host, "A")]
            matched = any(address in network for network in networks)
        else:
            matched = False
        if matched:
            return qualifier == "+"
    return redirect is not None and spf_passes(redirect, ip, resolve)


def check(spec, resolve=doh):
    problems = []
    for want in resolve_dkim(spec["records"]):
        found = [
            {"name": want["name"], "type": want["type"], "content": data, "priority": None}
            for data in resolve(want["name"], want["type"])
        ]
        if want["type"] == "MX":
            for record in found:
                priority, _, host = record["content"].partition(" ")
                record.update(content=host, priority=int(priority))
        owned = [record for record in found if owns(want, record)]
        if not any(same(want, record) for record in owned):
            problems.append(f"{want['type']} {want['name']}: want {value(want)}, found {[value(r) for r in owned] or 'nothing'}")
        elif len(owned) > 1:
            problems.append(f"{want['type']} {want['name']}: {len(owned)} records, want one")

    ips = resolve(spec["fqdn"], "A")
    for domain in spec["domains"]:
        records = spf_record(domain, resolve)
        if len(records) != 1:
            problems.append(f"SPF {domain}: {len(records)} records, want one")
            continue
        lookups = spf_lookups(domain, resolve)
        if lookups > SPF_LOOKUP_LIMIT:
            problems.append(f"SPF {domain}: {lookups} DNS lookups, over the limit of {SPF_LOOKUP_LIMIT}")
        for ip in ips:
            try:
                if not spf_passes(domain, ip, resolve):
                    problems.append(f"SPF {domain}: does not allow {spec['fqdn']} ({ip})")
            except SpfError as error:
                problems.append(f"SPF {domain}: fails for every sender: {error}")
        tags = [
            {key.strip(): value.strip() for key, _, value in (tag.partition("=") for tag in txt_value(d).split(";"))}
            for d in resolve(f"_dmarc.{domain}", "TXT")
        ]
        # The version must be the first tag, or receivers ignore the record.
        tags = [t for t in tags if next(iter(t.items())) == ("v", "DMARC1")]
        if len(tags) != 1 or tags[0].get("p") not in ("none", "quarantine", "reject"):
            problems.append(f"DMARC {domain}: want one record at _dmarc.{domain} with p=none, quarantine or reject")

    for problem in problems:
        print(problem)
    if problems:
        sys.exit(1)
    print("Every record is published, and every domain's SPF and DMARC is valid.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=["preview", "push", "check"])
    parser.add_argument("spec", help="services.mailHosting.dns.spec as JSON")
    args = parser.parse_args()
    with open(args.spec) as file:
        spec = json.load(file)
    if args.action == "check":
        check(spec)
    else:
        sync(spec, apply=args.action == "push")


if __name__ == "__main__":
    main()
