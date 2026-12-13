# Scripts

How to run every script that manages this stack. The [main README](../README.md)
explains why things are built the way they are. This page is the how.

## Before you run anything

- The repo can live anywhere and be called anything. Scripts find their own
  files, so you can run them from any folder. Examples here assume you are in
  the repo root.
- Settings come from `.env` (copy `.env.example`). Passwords and keys live in
  Docker secrets and the git-ignored `secrets/` folder.
- Your user needs to be able to run `docker`. Run scripts on the **manager**
  (the main server) unless a section says otherwise.
- A few scripts expect `.env` to be loaded into your shell first. Where that
  applies, run this once:

  ```bash
  set -a; . ./.env; set +a
  ```

- Words used below: **stack** is the main Docker Swarm deployment
  (`docker-stack.yml`), **standalone** means the separate
  `docker-compose.*.yml` files, **node** is one of the machines, and a
  **timer** is a systemd schedule that runs a script for you.

## "I want to..."

| I want to... | Run |
|---|---|
| Set up a new server | [Setup](#setup), in order |
| Check that everything is OK | `./scripts/status.sh` |
| Start or update part of the stack | `./scripts/deploy.sh <name>` |
| See which apps have updates | `./scripts/roll-unpinned.sh -DryRun` |
| Update those apps | `./scripts/roll-unpinned.sh` |
| Check Traefik and Authentik versions | `./scripts/check-pinned-versions.sh` |
| Put a new web app behind login | `./scripts/authentik-proxy-app.sh <slug> <host> <group>` |
| Take a backup right now | `./scripts/backup-local.sh` |
| Put an app back from backup | `./scripts/restore.sh app <name>` |
| Make a new web address work at home | `./scripts/sync-local-dns.py --apply` |
| Prove the off-site backup restores | `RESTORE_INTERVAL_DAYS=0 ./scripts/verify-backups.sh` |
| Fix "indexer unavailable" errors | `./scripts/arr/test-all-indexers.sh` |
| Fix an app behaving strangely after a forced update | `./scripts/check-swarm-zombies.sh` |
| Shrink one huge video | `./scripts/transcode.sh <file>` |
| Check my changes before pushing to git | `./scripts/ci-validate.sh` |

**Safety labels** used below:

- **Read-only**: looks and reports. Safe any time.
- **Changes things**: modifies the stack or files. Read the notes first.
- **Destructive**: can permanently delete data.

---

## Setup

Run these in this order on a new server.

| Step | Command | What it does |
|---|---|---|
| 1 | `./scripts/bootstrap.sh` | Starts Docker Swarm, creates the shared network, labels this node, creates folders, renders config files |
| 2 | `./scripts/init-secrets.sh` | Creates every password and key the stack needs |
| 3 | `./scripts/gen-prometheus-targets.sh` | Tells monitoring which addresses to probe |
| 4 | `./scripts/deploy.sh configured` | Deploys everything listed in `COMMON_DEPLOYMENT_COMPONENTS` |
| 5 | `./scripts/init-ntfy.sh` | Creates phone notification accounts, then redeploy with `./scripts/deploy.sh stack` |
| 6 | [Install the timers](#installing-the-timers) | Turns on backups, watchdogs and metrics |
| 7 | `./scripts/sync-local-dns.py --apply` | Makes your web addresses resolve locally (needs the `dns` part) |

### bootstrap.sh
**Changes things.** Safe to re-run: each step checks first. No arguments.

### init-secrets.sh
**Changes things.** Creates only what is missing. Existing secrets and files are
never overwritten, so it is safe to re-run.

```bash
./scripts/init-secrets.sh --check   # read-only: what exists, what is missing
./scripts/init-secrets.sh           # create what is missing
```

It asks for the values only you have (Cloudflare tokens, VPN key, Plex claim).
Leaving one blank skips it and you are asked again next time. Values that come
from a running app (two Authentik client secrets and the Crafty token) get a
random **placeholder** if left blank, so the first deploy works. The script
prints how to replace each one, and any other steps still to do. Generated
values you need to type elsewhere are saved under `secrets/`.

### init-ntfy.sh
**Changes things.** Run after the stack is up. Creates a `relay` account (can
only send) and a `phone` account (can only read). Passwords are saved under
`secrets/ntfy_*`. Each run issues new tokens. `NTFY_TOPIC` changes the topic
(default `alerts`).

### render-config.py and validate-env.py
Helpers that `deploy.sh` and `bootstrap.sh` call for you. `validate-env.py`
(**read-only**) checks that `.env` has every required value. `render-config.py`
builds local config files from the templates in the repo. To run by hand, load
`.env` first, then `python3 scripts/<name>.py`.

### gen-prometheus-targets.sh
**Changes things** (writes `prometheus/targets/*.json`). Run after changing your
domain or server IP, then `docker service update --force mediastack_prometheus`.

---

## Everyday operations

### deploy.sh
**Changes things.** The one way to start or update the stack. It loads `.env`,
which plain `docker stack deploy` does not.

```bash
./scripts/deploy.sh <name>
```

| Name | Deploys |
|---|---|
| `stack` | The main Swarm stack (also builds the local images) |
| `download` | VPN and torrent client |
| `plex` | Plex |
| `dns` | Pi-hole |
| `ai` | Ollama and Open WebUI |
| `comfyui` | Image generation (start it only when needed) |
| `tdarr` | Video transcoding |
| `audiomuse` | Music analysis |
| `hermes` | Hermes agent |
| `ids` | Suricata and CrowdSec security monitoring |
| `i2p` | I2P router |
| `home` | Home Assistant and Scrutiny |
| `configured` | Everything in `COMMON_DEPLOYMENT_COMPONENTS` |
| `recovery` | Brings back what is down after a reboot, without replacing running containers |

### roll-unpinned.sh
**Changes things.** Finds apps whose running version differs from the newest
image, and restarts those. Databases, Traefik, Authentik and a few others are
skipped on purpose.

```bash
./scripts/roll-unpinned.sh -DryRun   # list what would change
./scripts/roll-unpinned.sh           # do it
```

`-DryRun` downloads the images but restarts nothing. A full pass can be tens of
gigabytes and take a long time, so the script stops if Docker's disk drops below
25 GB free (`MIN_FREE_GB`). An update to the VPN briefly stops downloads.

### check-pinned-versions.sh
**Read-only.** Says whether Traefik or Authentik have a newer release. Needs the
GitHub CLI, logged in (`gh auth login`).

### antivirus-scan.sh
```bash
./scripts/antivirus-scan.sh full     # queue a full rescan (restarts the scanner)
./scripts/antivirus-scan.sh status   # show progress and results
```

### authentik-proxy-app.sh
**Changes things.** Creates or repairs a login gate for one web address.

```bash
./scripts/authentik-proxy-app.sh <slug> <host> <group[,group...]> [-DryRun]
./scripts/authentik-proxy-app.sh syncthing syncthing.example.com Admin
```

The groups must already exist. You still need to add the Traefik router with the
`authentik@file` middleware, and the DNS name.

### authentik-mattermost-app.sh
**Changes things.** One-time wiring of chat login to Authentik. Writes the client
ID and secret into `.env`. Run `./scripts/deploy.sh stack` afterwards. Add
`-DryRun` to preview. Every user needs an email address.

### sync-private-browsers.py
**Changes things** with `--apply`. Gives everyone in the Authentik `Browser`
group a private VPN browser. Needs `BROWSER_NODE_SSH` in `.env`.

```bash
./scripts/sync-private-browsers.py                  # preview
./scripts/sync-private-browsers.py --apply          # deploy
./scripts/sync-private-browsers.py --ensure-group   # create the group
```

Removing someone from the group removes their browser, but keeps their data.

---

## Health checks and troubleshooting

Start with `./scripts/status.sh` (**read-only**). It reports nodes, services,
containers, scheduled jobs, backup age and firing alerts, and exits non-zero if
anything needs a look.

| Script | Safety | When to use it | What you get |
|---|---|---|---|
| `arr/test-all-indexers.sh` | Re-tests indexers | After fixing the VPN, DNS or proxy. Each app remembers failures separately | Health per app for Prowlarr, Sonarr, Radarr, Lidarr |
| `check-swarm-zombies.sh` | Read-only | An app acts oddly, or after `docker service update --force` | Services with more copies running than they should have. Needs SSH to the other nodes |
| `check-shared-secrets.sh` | Read-only | VPN proxy rejects logins | `OK`, `DRIFT` or `SKIP` per password pair. Never prints values |
| `check-backup-coverage.sh` | Read-only | After adding an app | Data that no backup includes |
| `check-unit-paths.sh` | Read-only | After installing or editing timers | Units pointing at the wrong folder |
| `swarm-preflight.sh` | Read-only | Before deploying a new service (`deploy.sh stack` runs it) | Services with data that are not pinned to a node |
| `check-example-drift.sh` | Read-only | After editing Homer or Cloudflare config | Differences between your real file and its `.example` |
| `check-repository-privacy.sh` | Read-only | Before pushing | Your domain, IPs or paths found in tracked files |
| `ci-validate.sh` | Read-only | Before pushing | Runs the static checks, including shellcheck and the privacy check |

New files are only privacy-checked once git tracks them, so `git add` first.

---

## Backups

| Script | Safety | Runs | Purpose |
|---|---|---|---|
| `backup-local.sh` | Writes backups, deletes ones older than 14 days | Daily 02:00 | Copies app settings and databases to another disk |
| `backup-offsite.sh` | Uploads, prunes old snapshots | Daily 04:30 | Encrypted copy in Backblaze B2 |
| `verify-backups.sh` | Read-only on your data | Sunday 07:00 | Checks the off-site copy and test-restores it |
| `check-node-backups-are-real.sh` | Read-only | Daily 04:00 | Confirms the worker nodes' backups are fresh and complete |
| `dump-databases.sh` | Writes dumps | Called by both backups | `./scripts/dump-databases.sh <folder>` |
| `node-backup-receive.sh` | Not run by hand | Over SSH | Accepts each worker's backup on the manager |
| `reset-offsite-repo.sh` | **Destructive** | Never automatically | Deletes the whole off-site backup |

**Media files are not backed up.** Only settings, databases and secrets.

```bash
./scripts/backup-local.sh              # to COMMON_BACKUP_LOCAL
./scripts/backup-local.sh /some/folder # or somewhere else
```

**Off-site setup.** Create `secrets/restic.env`:

```
RESTIC_REPOSITORY=b2:your-bucket-name:mediastack
RESTIC_PASSWORD=<strong password; if you lose it, the backup is gone>
B2_ACCOUNT_ID=<Backblaze key ID>
B2_ACCOUNT_KEY=<Backblaze key>
```

Keep a copy of this file somewhere off the server. It is inside the encrypted
backup too, but you need it to open the backup.

**Verify options:** `RESTORE_INTERVAL_DAYS=0` forces the restore tests now.
`RESTORE_PATH`, `DB_RESTORE_DUMP` and `DB_RESTORE_IMAGE` pick what gets tested.

**reset-offsite-repo.sh** is only for a stuck, over-quota backup. It asks you to
type `DELETE`. Confirm you have a good local backup first.

### restore.sh (putting things back)
**Destructive with `--apply`.** Without it you only see the plan.

```bash
./scripts/restore.sh list                       # local backups
./scripts/restore.sh list <backup>              # what one holds
./scripts/restore.sh app radarr                 # plan
./scripts/restore.sh app radarr --to /tmp/look  # unpack elsewhere to inspect
./scripts/restore.sh app radarr --apply         # replace the live data
./scripts/restore.sh db authentik --apply       # load a database dump
./scripts/restore.sh offsite list               # off-site snapshots
./scripts/restore.sh offsite fetch /data/appdata/radarr /tmp/fetched
```

The newest local backup is used unless you add `--from <backup>`.

To restore an app: stop it (`docker service scale mediastack_radarr=0`, or
`docker stop <name>` for standalone), run with `--apply`, type the name to
confirm, then start it (`=1`). For a database, stop the app but leave its
database running.

Whatever gets replaced is saved in `.pre-restore/` first (next to the media
app data for `media-appdata-*`). Delete those copies once you are happy.
Off-site restores only fetch files into an empty folder for you to copy from.

---

## Media tools

### transcode.sh (shrink one video)
**Changes things.** Uses the GPU. Avoid running it while people are streaming.

```bash
./scripts/transcode.sh <file>              # makes a smaller copy beside it
./scripts/transcode.sh <file> --cq 24      # higher quality, bigger file (default 28)
./scripts/transcode.sh <file> --1080p      # also downscale
./scripts/transcode.sh <file> --replace    # swap out the original
./scripts/transcode.sh <file> --no-dv      # skip Dolby Vision / HDR10+
```

Keeps one audio track and English text subtitles. Without `--replace` the result
is `<name>.__transcode__.mkv`. Watch it before using `--replace`: the safety
check compares total length only, so a cut-off picture with full audio passes.

### Tdarr (shrink the whole library)
```bash
./scripts/tdarr-hdr-tools.sh                      # once: installs the HDR helpers
./scripts/tdarr-shrink-flow.py                    # create or update the workflow
./scripts/tdarr-shrink-flow.py --libraries test   # try it on test clips first
./scripts/tdarr-shrink-flow.py --libraries movies,tv
./scripts/tdarr-shrink-flow.py --pause movies,tv  # stop processing
./scripts/tdarr-shrink-flow.py --remove test      # forget a library (files stay)
```

**Changes things.** Enabled libraries replace original files. Running the script
overwrites edits made in the Tdarr web page. `tdarr/flows/restore-dynamic-hdr.sh`
is called by the workflow, not by you.

### arr/strip-quality-source.sh
Renames `[Bluray-1080p]` to `[1080p]`. It runs automatically as a Custom Script
connection in Radarr and Sonarr. To fix an existing library (**changes
files**, no preview):

```bash
docker exec radarr /scripts/strip-quality-source.sh --all
docker exec sonarr /scripts/strip-quality-source.sh --all
```

### lidarr-file-categories.py
Sorts albums into Albums, Singles & EPs, Live and so on. A timer runs it every
15 minutes. To run it now:

```bash
sudo systemctl start mediastack-lidarr-filer.service
```

To preview or limit it to one artist, run the `docker run` command from
`systemd/mediastack-lidarr-filer.service`, leaving out `--apply` (preview) or
adding `--artist "Name"`.

### fetch-lyrics.py
Downloads lyrics into small files beside each track. Never edits the audio.

```bash
./scripts/fetch-lyrics.py --limit 50 --dry-run   # try a few
./scripts/fetch-lyrics.py                        # whole library
```

`--workers` and `--pause` control speed. `MUSIC_ROOT` changes the folder.

### difm-grab.py
Downloads whole tracks from DI.FM channels into a staging folder, tagged with
artist, title and channel. It uses the same API the web player does, so each file
is a complete 320 kbps MP3, never a stream recording. Tracks already grabbed are
skipped on later runs. Check the service's terms before using it.

```bash
./scripts/difm-grab.py --list-channels        # channel keys
./scripts/difm-grab.py --probe trance         # check the token, nothing downloaded
./scripts/difm-grab.py --max 20 trance        # grab up to 20 new tracks
```

The `difm-grab` timer runs it nightly at 03:10 over the channels in `DIFM_CHANNELS`
(space-separated keys in quotes, for example `"trance deephouse"`). A run only gets what each
channel has queued next, a few tracks each. If every channel is refused the unit
shows as failed and your phone gets a "DI.FM grabber token expired" alert, which
means the token expired. By hand, add `--notify` to get the same alert. `./scripts/install-units.sh difm-grab`
installs it, and a plain `install-units.sh` skips it until both settings exist.

Set `DIFM_AUDIO_TOKEN` in `.env`: the `audio_token` your logged-in browser sends to
`api.audioaddict.com` (dev tools, Network tab, filter `audioaddict`). It lasts as
long as the browser session, so re-copy it when the script reports a 403. Files go
to `DIFM_STAGING_DIR`, default `<COMMON_MEDIA>/difm-staging`. Review them there
before moving anything into the library.

#### Reviewing and promoting what it grabbed
Nothing moves from staging into the library on its own. `difm-review.py` does that
in steps you control:

```bash
./scripts/difm-review.py plan             # writes review.tsv, looks up albums
# edit <staging>/review.tsv: set keep to n for tracks you do not want
./scripts/difm-review.py promote          # dry run, shows what would move
./scripts/difm-review.py promote --apply  # tag and move the keepers
./scripts/difm-review.py purge --apply    # delete the tracks marked n
```

DI.FM supplies no album, so the grabber tags each file with a placeholder album,
"DI.FM <channel>". `plan` asks MusicBrainz for a real album, one request a second,
so about 10 minutes for 500 tracks. It accepts a result only when MusicBrainz scores
it 95 or better, the release is Official and the artist matches. Expect only a
minority to match, since many tracks are singles and DJ edits MusicBrainz does not
list. A remix can match the original's album, and some matches are DJ-mix
compilations, so read the album column before you promote. Blank or fix any album
you do not like. Tracks with no match keep the placeholder.

Run `plan` again after new grabs. It keeps your earlier keep and album edits and
only looks up new files, and it retries any marked `lookup-failed`. Keepers go to
`DIFM_MUSIC_DIR`, default `<COMMON_MEDIA>/Music/DI.FM/<Channel>/`. Start a Navidrome
scan afterwards. `promote` and `purge` are dry runs unless you pass `--apply`.

#### Keeping the token fresh from your browser
Instead of copying `audio_token` by hand, a userscript can send it for you.
`difm-token.user.js` runs in your logged-in browser on di.fm, spots the token the
player uses, and posts it to `difm-token-listener.py` on `127.0.0.1`. The listener
asks the DI.FM API whether the token works and only then rewrites
`DIFM_AUDIO_TOKEN` in `.env`. The grabber reads `.env` on every run.

1. On the machine with the browser: `./scripts/install-units.sh difm-token`, then
   `sudo systemctl start mediastack-difm-token`.
2. In Tampermonkey or Violentmonkey, create a new script and paste in
   `scripts/difm-token.user.js`.
3. Open di.fm while logged in. The journal shows `updated DIFM_AUDIO_TOKEN`.

The browser and the repo must be on the same machine, since the listener only
accepts local connections. To change the port, set `DIFM_TOKEN_PORT` in `.env` and
`PORT` in the userscript. The token still only refreshes when a di.fm tab is open,
so the expiry alert stays useful as the backstop.

### Podcasts (PinePods)

| Script | Fixes | Usage |
|---|---|---|
| `podcast-comm-strip.py` | A show that imports zero episodes | `python3 scripts/podcast-comm-strip.py <show-folder>` to report, add `--apply` to fix, `--restore` to undo |
| `podcast-extract-covers.py` | Missing artwork on `.m4a` files | `python3 scripts/podcast-extract-covers.py <show-folder> <artwork-folder> <out.tsv>`. The `.tsv` lists the database updates still to be made |
| `backfill-podcast-people-art.sh` | Missing host photos | `./scripts/backfill-podcast-people-art.sh`. Only fills empty ones |

### navidrome-audiomuse-plugin.sh
Installs or updates the AudioMuse plugin. Then
`docker service update --force mediastack_navidrome`.

---

## Local DNS

`sync-local-dns.py` adds every web address Traefik serves to Pi-hole, so devices
at home connect directly. Run it after adding an app.

```bash
./scripts/sync-local-dns.py           # preview
./scripts/sync-local-dns.py --apply   # add the missing names
```

It only adds, never removes. Plex is left out on purpose. Exclude other names
with `LOCAL_DNS_EXCLUDE="name1 name2"` in `.env`.

---

## Storage migration (rarely needed)

For moving app data from Docker volumes into `.appdata/`.

1. Stop the app.
2. `./scripts/migrate-volume-to-appdata.sh <volume>[:<folder>]` copies and
   verifies. The original is not touched.
3. Point `docker-stack.yml` at the new folder, redeploy, test the app.
4. Weeks later, clean up:

```bash
./scripts/cleanup-migrated-volumes.sh --status   # where things stand
./scripts/cleanup-migrated-volumes.sh            # preview
./scripts/cleanup-migrated-volumes.sh --force    # DESTRUCTIVE: delete old volumes
```

It refuses to delete until three successful off-site backups include the new
location.

---

## Automatic jobs

You normally never run these by hand. To run one now and read its output:

```bash
sudo systemctl start mediastack-<name>.service
journalctl -u mediastack-<name>.service -n 50
systemctl list-timers 'mediastack-*'            # when each last ran
```

| Timer (`mediastack-...`) | Script | How often | What it does |
|---|---|---|---|
| `backup-local` | `backup-local.sh` | Daily 02:00 | Local backup |
| `check-node-backups` | `check-node-backups-are-real.sh` | Daily 04:00 | Checks worker backups |
| `backup-offsite` | `backup-offsite.sh` | Daily 04:30 | Off-site backup |
| `verify-backups` | `verify-backups.sh` | Sunday 07:00 | Restore test |
| `ai-digest` | `ai-digest.py` | Daily 07:45 | Sends a summary of problems to your phone |
| `media-watchdog` | `media-watchdog.py` | Every 6 hours | Finds media the apps missed or imported badly |
| `vpn-watchdog` | `vpn-watchdog.sh` | Every 2 minutes | Restarts the torrent client when the VPN address changes |
| `authentik-watchdog` | `authentik-watchdog.py` | Every 5 minutes | Alerts on new accounts |
| `lidarr-filer` | `lidarr-file-categories.py` | Every 15 minutes | Sorts new music |
| `trim-logs` | `trim-runaway-logs.sh` | Hourly | Empties two log files that grow too big |
| `router-exporter` | `router-exporter.py` | Every 2 minutes | Router statistics |
| `crowdsec-geo` | `crowdsec-geo.py` | Every 15 minutes | Attack source map |
| `prowlarr-metrics` | `prowlarr-indexer-metrics.py` | Every 15 minutes | Indexer success rates |
| `conversions-exporter` | `conversions-exporter.py` | Every minute | Tdarr and GPU statistics |
| `bridge-exporter` | `bridge-exporter.py` | Every 2 minutes | Filtering bridge statistics |
| `bridge-watch-report` | `bridge-watch-report.py --notify` | Daily 09:00 | Filtering bridge summary |

Useful settings (environment variables):

- `ai-digest.py`: `AI_DIGEST_MODEL`, `AI_DIGEST_REASONING`, `AI_DIGEST_BASE_URL`,
  `AI_DIGEST_ALWAYS_PUSH=1`. Pointing it at an online AI service sends your
  alert text and hostnames to that service.
- `trim-runaway-logs.sh`: `EVE_MAX`, `ACCESS_MAX` (size limits in bytes).
- `check-node-backups-are-real.sh`: `MAX_AGE_HOURS` (36), `MIN_RATIO` (0.5).

Boot and emergency services (no timer, install instructions are in each file or
the main README): `mediastack-recovery`, `mediastack-download-up`,
`mediastack-nvidia-cdi`, `ttyd`, `cloudflared-emergency`.

### Installing the timers

The files in `systemd/` use the placeholder `/home/youruser`. This script swaps
in your real folder and user, installs them and turns them on.

```bash
./scripts/install-units.sh              # every scheduled job
./scripts/install-units.sh recovery     # only the ones you name
./scripts/install-units.sh --to /tmp/u  # just write the files, to look at them
```

Run it as your normal user. It asks for sudo itself. Router and bridge jobs are
skipped if you have not configured those.

### Moving or renaming the repo folder

1. In `.env`, set `COMMON_CONFIG` to the new folder plus `/.appdata`.
   (`deploy.sh` refuses to run until it points somewhere real.)
2. `./scripts/install-units.sh`
3. `./scripts/deploy.sh configured`
4. If you have worker nodes, their backup keys still point at the old folder.
   Set `repo_dir` in `ansible/inventory.ini` to the new folder and re-run the
   node-maintenance playbook.

---

## Filtering bridge

For the separate firewall box in `COMMON_BRIDGE_HOST`. Needs SSH access to it.

```bash
set -a; . ./.env; set +a
./scripts/bridge-fix-bpf-buffer.sh --check   # read-only
./scripts/bridge-fix-bpf-buffer.sh           # apply; restarts its Suricata
python3 scripts/bridge-watch-report.py       # print a summary
```

---

## Worker nodes

These live in `nuc-nodes/common/` and are installed on the workers by Ansible
(see [ansible/README.md](../ansible/README.md)). From the `ansible/` folder:

```bash
ansible-playbook playbooks/node-maintenance.yml --ask-become-pass --check --diff  # preview
ansible-playbook playbooks/node-maintenance.yml --ask-become-pass                # install
```

| Script | How often | What it does |
|---|---|---|
| `mediastack-node-backup.sh` | Daily 01:15 | Sends the node's data to the manager |
| `mediastack-node-update.sh` | Sunday 02:00 | Updates the system, reboots at 03:30 if needed |
| `mediastack-node-postboot.sh` | After boot | Confirms the node came back properly |
| `mediastack-node-btrfs.sh stats` / `scrub` | Hourly / monthly | Checks the mirrored disks |
| `mediastack-node-smart.py` | Daily 06:15 | Checks drive health |

Node settings are in `/etc/mediastack-node.conf` on each worker. Change them in
the Ansible inventory, not on the node.

`nuc-nodes/C2-Swarm-01/tdarr-node-phoenix.*` restarts the Tdarr worker nightly
after the router reboots.

**Router:** `router/minecraft-port-toggle.sh open|close <port> <protocol>` runs
on the router, triggered by the Minecraft watcher. It only allows listed ports,
and it can only forward to one host: the Minecraft machine.

That host is not in the repo. It is read from a file beside the script on the
router:

```
# /jffs/scripts/minecraft-port-toggle.conf  (on the router, never in git)
MC_HOST=192.168.1.5
```

Copy `router/minecraft-port-toggle.conf.example` and put your Minecraft host's
LAN address in it. With no conf file, or a value that is not an IPv4 address,
the script refuses to do anything. So create the conf **before** you copy a new
`minecraft-port-toggle.sh` onto the router, or opening a game port will fail
until you add it.

**Minecraft node:** `nuc-nodes/C2-Swarm-02/docker-compose.crafty.yml` binds
Crafty's ports to the node's LAN address, taken from `COMMON_CRAFTY_HOST_IP`.
The node has no checkout of this repo, so put that one line in a `.env` beside
the compose file on the node (for example `~/.env`) before running
`docker compose up -d`. Without it, compose stops with a clear message rather
than listening on every interface. Use the same address as `MC_HOST` above.

---

## Adding a script

Start it with a short comment saying what it does, why, and how to run it. Give
anything that changes data a preview mode. Add it to this page, and run
`./scripts/ci-validate.sh`.
