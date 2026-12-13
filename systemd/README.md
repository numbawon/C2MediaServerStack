# systemd

The units that run the stack's scheduled jobs and a few host services. They are the host-side half of the stack: backups, watchdogs, metric exporters, updates and recovery after boot.

## Installing

The files say `/home/youruser/C2MediaServerStack` and `User=youruser`. Do not copy them by hand. Use the installer, which writes the real folder and your user into each unit, installs them and enables the timers:

```
./scripts/install-units.sh                  # every scheduled job
./scripts/install-units.sh night-shift      # only the named ones (with or without "mediastack-")
./scripts/install-units.sh --to /tmp/units  # write the rendered files there and stop
```

- Run it as your normal user, not with sudo. It asks for sudo itself.
- Re-run it after moving the repo.
- Jobs for hardware you have not set up (the filtering bridge, the router exporter) are skipped unless `COMMON_BRIDGE_HOST` or `COMMON_LAN_ROUTER` is set, or you name them.
- `scripts/check-unit-paths.sh` checks that installed units point at real paths.

## Scheduled jobs

| Timer | When | Job |
|---|---|---|
| `backup-local` | Daily 02:00 | Local snapshot of configs |
| `backup-offsite` | Daily 04:30 | Off-site backup with restic |
| `check-node-backups` | Daily 04:00 | Node backups arrived, are readable and are not empty |
| `verify-backups` | Sundays 07:00 | `restic check` and a restore test |
| `night-shift` | Wednesdays 04:30 | Weekly image updates, with checks and rollback |
| `ai-digest` | Daily 07:45 | AI summary of alerts and media findings, pushed to your phone |
| `media-watchdog` | 00:20, 06:20, 12:20, 18:20 | Media library consistency checks |
| `bridge-watch-report` | Daily 09:00 | Filtering-bridge report (needs the bridge) |
| `trim-logs` | Hourly | Trims runaway log files (Suricata, Traefik access log) |
| `vpn-watchdog` | After boot, repeating | Checks the VPN's public IP |
| `authentik-watchdog` | After boot, repeating | Exports Authentik account state as metrics (`scripts/authentik-watchdog.py`) |
| `difm-grab` | Daily 03:10 | Grabs new DI.FM tracks into the staging folder (needs `DIFM_AUDIO_TOKEN` and `DIFM_CHANNELS`) |
| `lidarr-filer` | After boot, repeating | Files Lidarr downloads by category |
| `conversions-exporter` | After boot, repeating | Tdarr and GPU metrics |
| `prowlarr-metrics` | After boot, repeating | Indexer outcome metrics |
| `crowdsec-geo` | After boot, repeating | Where CrowdSec alerts come from |
| `bridge-exporter`, `router-exporter` | After boot, repeating | Bridge and router metrics (need that hardware) |

The repeat interval is set in each `.timer` file. Open it to see or change it.

## Services without a timer

| Unit | What it does |
|---|---|
| `mediastack-recovery.service` | After boot, re-applies the standalone compose files (`scripts/deploy.sh recovery`). |
| `mediastack-download-up.service` | Starts the VPN download stack in dependency order. |
| `mediastack-nvidia-cdi.service` | Regenerates the NVIDIA CDI spec before Docker starts. |
| `cloudflared-emergency.service` | An SSH tunnel that works even when the Docker stack is down. |
| `mediastack-difm-token.service` | Local helper (127.0.0.1 only) that keeps `DIFM_AUDIO_TOKEN` in `.env` fresh from your browser. Install with `./scripts/install-units.sh difm-token`, then `sudo systemctl start mediastack-difm-token`. |
| `ttyd.service` | A web terminal on the docker bridge only, reached through Traefik. |

## Drop-ins and host config

These are not standalone units. Each file says where to install it.

| File | Install to | Does |
|---|---|---|
| `10-mediastack-hardening.conf` | `/etc/ssh/sshd_config.d/` | Key-only SSH, no password login, no root login. |
| `docker-service-mediastack-recovery.conf` | `/etc/systemd/system/docker.service.d/` | Runs the recovery service after a plain `systemctl restart docker`, which otherwise leaves standalone containers down. |

## Checking on things

```
systemctl list-timers 'mediastack-*'            # what runs next
systemctl status mediastack-night-shift.service # last run
journalctl -u mediastack-vpn-watchdog -n 50     # its log
```

A failed unit raises the `SystemdUnitFailed` alert, so you are told without checking.

## Adding a job

1. Write the script in `scripts/` with a header comment saying what it does and why.
2. Add `mediastack-<name>.service` (and a `.timer` if it is scheduled) here, using `/home/youruser/C2MediaServerStack` and `User=youruser`.
3. Run `./scripts/install-units.sh <name>`.
4. If it should alert when it fails or goes quiet, add a rule in `prometheus/rules/`.
