#!/usr/bin/env python3
"""Teach Pi-hole the names Traefik serves, so home traffic stays at home.

    scripts/sync-local-dns.py           show what would be added
    scripts/sync-local-dns.py --apply   add it and reload Pi-hole

Without a local record, a device in the house reaches your own apps by going
out to Cloudflare and back. This reads every Host(`name.<domain>`) rule from
the compose and Traefik files and adds the missing names to Pi-hole's
dns.hosts entry for this server (COMMON_LAN_IP).

It only ever adds. Entries for other addresses are left exactly as they are,
and names pointing here with no matching rule are listed, not removed. No
wildcard is used on purpose: some names on the domain are not served by
Traefik and must keep resolving publicly.

Plex is excluded: its direct connection uses a port that is only forwarded on
the router, so pointing it at this server breaks playback. Add more with
LOCAL_DNS_EXCLUDE="name1 name2" in .env.

Run on the node with the primary Pi-hole. A secondary Pi-hole picks the
change up through nebula-sync.
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONTAINER = "pihole"
ALWAYS_EXCLUDE = {"plex"}


def load_env():
    env = {}
    for line in (ROOT / ".env").read_text().splitlines():
        m = re.match(r"\s*([A-Za-z_]\w*)=(.*)", line)
        if m:
            env[m.group(1)] = m.group(2).strip().strip("\"'")
    return env


def served_names(domain):
    placeholder = r'(?:\$\{COMMON_DOMAIN\}|\{\{\s*env "COMMON_DOMAIN"\s*\}\}|' + re.escape(domain) + ")"
    rule = re.compile(r"Host\(`([a-z0-9-]+)\." + placeholder + r"`\)")
    files = [ROOT / "docker-stack.yml", *ROOT.glob("docker-compose*.yml"), *ROOT.glob("traefik/dynamic/*.yml")]
    names = set()
    for path in files:
        for line in path.read_text().splitlines():
            if not line.lstrip().startswith("#"):
                names.update(rule.findall(line))
    return names


def pihole(*args):
    r = subprocess.run(["docker", "exec", CONTAINER, *args], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"{' '.join(args[:3])} failed: {(r.stderr or r.stdout).strip()}")
    return r.stdout.strip()


def parse_hosts(text):
    """FTL prints `[ ip a b, ip c ]`; each entry is one hosts-file line."""
    inner = text.strip().removeprefix("[").removesuffix("]")
    return [entry.split() for entry in inner.split(",") if entry.split()]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--apply", action="store_true", help="write to Pi-hole (default: preview)")
    args = ap.parse_args()

    env = load_env()
    domain, ip = env.get("COMMON_DOMAIN"), env.get("COMMON_LAN_IP")
    if not domain or not ip:
        sys.exit("COMMON_DOMAIN and COMMON_LAN_IP must be set in .env")

    excluded = ALWAYS_EXCLUDE | set(env.get("LOCAL_DNS_EXCLUDE", "").split())
    wanted = {f"{n}.{domain}" for n in served_names(domain) - excluded}
    if not wanted:
        sys.exit("found no Host() rules, refusing to continue")

    entries = parse_hosts(pihole("pihole-FTL", "--config", "dns.hosts"))
    known = {name for e in entries for name in e[1:]}
    missing = sorted(wanted - known)
    here = next((e for e in entries if e[0] == ip), None)
    stale = sorted(set(here[1:]) - wanted) if here else []

    print(f"{len(wanted)} names served, {len(wanted) - len(missing)} already in Pi-hole")
    for name in missing:
        print(f"  add    {name} -> {ip}")
    for name in stale:
        print(f"  note   {name} points here but has no Host() rule (left alone)")

    if not missing:
        print("nothing to add")
        return
    if not args.apply:
        print("preview only: re-run with --apply")
        return
    if here is None:
        here = [ip]
        entries.insert(0, here)
    here.extend(missing)
    pihole("pihole-FTL", "--config", "dns.hosts", json.dumps([" ".join(e) for e in entries]))
    # Without a reload, cached public answers keep being served alongside.
    pihole("pihole", "reloaddns")
    print(f"added {len(missing)} name(s)")


if __name__ == "__main__":
    main()
