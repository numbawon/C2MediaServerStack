# nuc-nodes

Configuration for the worker machines, kept in git so a node's setup is never the only copy. The nodes do not have a checkout of this repo, so everything here is self-contained and gets copied to them.

## Layout

```
common/        the maintenance kit installed on every worker
C2-Swarm-01/   files for the first worker (a second Pi-hole, a Tdarr worker, private browsers)
C2-Swarm-02/   files for the second worker (Crafty and Minecraft)
```

## common/: the maintenance kit

Installed by the Ansible playbook `ansible/playbooks/node-maintenance.yml` (see `ansible/README.md`). It is idempotent, and a second run reports 0 changes.

| Unit | When | Does |
|---|---|---|
| `mediastack-node-update` | Sundays 02:00 | Snapshot, update, and book a reboot only if the update touched something that needs one. |
| `mediastack-node-postboot` | After boot | Checks the media mount, swarm membership and standalone containers came back. Reports to Prometheus either way. |
| `mediastack-node-btrfs-stats` | Hourly | Per-disk error counters and a check that every profile is still RAID1. |
| `mediastack-node-btrfs-scrub` | Monthly, 1st at 04:30 | Full scrub, then its totals. |
| `mediastack-node-smart` | Daily 06:15 | NVMe wear, spare capacity and media errors as metrics. |
| `mediastack-node-backup` | Daily 01:15 | Copies node-local state to the manager, where the manager's local and off-site backups pick it up. |

Per-host settings live in `ansible/inventory.ini` (git-ignored). `ansible/inventory.ini.example` lists the variables.

## C2-Swarm-01

| File | What it is |
|---|---|
| `docker-compose.pihole2.yml` | A second, independent Pi-hole so DNS survives the manager going down. Lists sync from the primary through nebula-sync. |
| `docker-compose.tdarr-node.yml` | A Tdarr worker using the node's AMD GPU over VAAPI, connecting to the server on the manager. |
| `tdarr-node-phoenix.service` and `.timer` | Restarts the Tdarr worker at 03:10 each night, because it does not reconnect after the router's 03:00 reboot. |
| `browser/` | The private-browser setup: a gate that asks Authentik who is calling, and a Squid proxy that is the only way out, via the VPN. |

## C2-Swarm-02

| File | What it is |
|---|---|
| `docker-compose.crafty.yml` | Crafty Controller for managing Minecraft servers. Needs `COMMON_CRAFTY_HOST_IP` (the node's LAN address) in a `.env` beside it on the node, or `docker compose up` refuses to start. The router side needs the matching `MC_HOST`, see `scripts/README.md`. |

## Deploying a standalone compose file

Copy the file to the node and run `docker compose -f <file> up -d` there. Compose reads a `.env` in the same folder, so put the variables each file asks for in it. Add the container name to `node_postboot_containers` in the inventory so the post-boot check watches it.

## Gotchas

- The nodes depend on the manager's Pi-hole for DNS.
- Tdarr identifies a node by its real node ID, not its name.
- Everything here is Arch Linux with btrfs RAID1 on two NVMe drives.
