# C2MediaServerStack

A self-hosted home server on Docker Swarm that started as a media server and
grew into most of what a household uses. It runs on one machine, and can spread
some work across extra worker nodes.

It handles:

- **Media:** requesting (Seerr, Ombi), managing (the `*arr` apps and Prowlarr),
  downloading through a VPN, shrinking oversized video (Tdarr), and playing it
  back: movies and TV, music, audiobooks, podcasts, ebooks, comics and photos.
- **Household:** family chat, a password vault, a planner, file access, home
  automation and network-wide ad blocking.
- **Local AI:** language models and image generation on its own GPU.
- **Looking after itself:** metrics, logs, phone alerts, intrusion and malware
  scanning, and tested local and off-site backups.

Four ideas hold it together:

1. **One front door.** Every web app is reached through Traefik, normally by way
   of a Cloudflare Tunnel, so no inbound port is needed for them. The
   exceptions are deliberate: a router port forward so Plex can stream directly
   (see "TLS certificates"), and game server ports.
2. **One login for almost everything.** Authentik provides single sign-on, using
   whichever of three methods each app supports. A few apps, Plex among them,
   keep their own login on purpose.
3. **The Docker socket stays locked away.** Only a narrowly scoped proxy touches
   it, plus cAdvisor, read-only, for container metrics.
4. **No secrets in git.** Your domain, passwords and tunnel IDs live in
   git-ignored files; the repo carries templates. The folder can be named and
   placed anywhere. Some LAN addresses and node names for the optional extra
   machines are still written into a few files, so edit those if you use them.

The one part that became general-purpose software,
[Organizarr](https://github.com/numbawon/organizarr), lives in its own project.

This README explains the whole thing well enough for someone else to stand it up
and understand what they are running, not just copy and paste it. For how to run
each management script, see [scripts/README.md](scripts/README.md).

## What's in the stack

| Service | Role |
|---|---|
| **Traefik** | Reverse proxy. The only thing with an entrypoint; routes every hostname to the right backend. |
| **Cloudflare Tunnel** (`cloudflared`) | Outbound-only connection to Cloudflare's edge, so web apps need no port forwarding. |
| **Authentik** | SSO. Gates almost everything behind a login before Traefik will even proxy the request. |
| **Postgres, Redis** | Authentik's database and session/cache store. |
| **Portainer** | Docker management UI, itself gated by Authentik (both the outer forward-auth gate *and* its own real OIDC login -- see below). |
| **Pi-hole** | Network-wide DNS ad-blocking; also this stack's local DNS. |
| **docker-socket-proxy** | The *only* thing that touches `/var/run/docker.sock` directly. Everything else that needs Docker API access goes through this, scoped to a minimal read-mostly permission set. |
| **Diun** | Watches registries and *notifies* when a newer image ships. It has no write access and updates nothing itself. The weekly night shift applies most updates with rollback, and a short list is updated by hand; see "Updates". Replaced Watchtower. |
| **Prometheus, Alertmanager, alert-relay, ntfy** | The alert path. Prometheus evaluates rules, Alertmanager routes them, `alert-relay` formats them, ntfy pushes them to a phone. |
| **Recyclarr** | Syncs TRaSH Guides quality profiles and custom formats into Sonarr/Radarr. No web UI and no API: a cron'd one-shot, so there is no hostname and no Authentik application. |
| **Cleanuparr** | Removes stalled, slow and known-malware downloads from the *arr queues and re-searches, and deletes imported downloads at ratio 4 or after 60 days of seeding. Admin tier, because it deletes things. |
| **Mattermost** | Family chat and the place AI bots live (Hermes and others post through bot tokens over the private `chat` network). Public at `chat.<domain>`, Household tier, logs in through Authentik via Team Edition's GitLab OAuth slot (`scripts/authentik-mattermost-app.sh`), deliberately not forward-auth gated because the apps cannot follow it. Own Postgres, included in the database dumps. |
| **Vaultwarden** | Password vault, compatible with the Bitwarden apps. Household tier, signs in through Authentik, and each person's master password still unlocks their own vault. The web vault is forward-auth gated; the sync API is not, so the apps can reach it. The admin page has its own hostname, `vault-admin.<domain>`, Admin tier. |
| **Yuvomi** | Household planner (`planner.<domain>`), including chores and budget. Household tier: forward-auth gated, with its own OIDC login. Its database is encrypted at rest, and losing the `yuvomi_db_encryption_key` secret makes it unreadable. |
| **Audiobookshelf** | Audiobooks. Household tier, native OIDC, deliberately not forward-auth gated. Podcasts moved to PinePods, which is built for them. |
| **Immich** | Photos and video. Household tier, native OIDC, deliberately not forward-auth gated. Runs its own Postgres and Redis. |
| **Sonarr, Radarr, Lidarr, LazyLibrarian, Mylar3** | Library management for TV, movies, music, ebooks and comics -- find, grab, rename, organize. |
| **Komga** | Comics and manga server, reading `Comics/`. Mylar3 fills that tree; Komga mounts it read-only so two managers never fight over the same filenames. Its client paths are not forward-auth gated (see below), and `/api/v1/claim` is gated separately because it can hand over admin on an empty database. |
| **Suwayomi** | Manga downloader and reader. Saves chapters as CBZ into `Manga/` from online sources via extensions (none preconfigured). Komga does not read that folder. Mylar3 follows ComicVine's western catalog and never found manga. Admin tier: it has no content filter and its extension catalog includes adult sources, so it is bound to `Admin` through its own Authentik application (`scripts/authentik-proxy-app.sh suwayomi suwayomi.<domain> Admin`). |
| **Tidarr** | Tidal downloader: search or paste a Tidal link and it saves lossless FLAC into `Music/` for Navidrome and Plex. Needs a Tidal subscription, authorized once from the UI. Admin tier, because it spends one person's account (`scripts/authentik-proxy-app.sh tidarr tidarr.<domain> Admin`). After each download it asks Navidrome for a library scan, using a `tidarr` account (an admin, since Navidrome only lets admins scan) whose password is the `navidrome_tidarr_password` secret. Lidarr also scans that tree, so check its tag-sync setting before trusting tag edits on files it maps. |
| **FluxCP** | Web panel for the self-hosted Ragnarok Online server: account and character lookup, admin tools. The game server is outside this stack (its own repo and compose file on C2-Swarm-01); only the panel container joins the `edge` overlay and Traefik routes to it. Admin tier. |
| **Bazarr** | Subtitle management for Sonarr/Radarr's libraries. |
| **traefik-manager** | Web UI for Traefik's dynamic configuration. The highest-privilege app here: the file it writes defines routers and middlewares, so it can take `authentik@file` off any service. Admins-only, and it never touches the templated `dynamic.yml`. |
| **Prowlarr** | Centralized indexer management -- add an indexer once, it syncs to every `*arr` app instead of configuring each separately. |
| **Seerr** | The request front-end (actively-maintained Overseerr fork) -- where you or your family actually ask for something to be added. |
| **Ombi** | Music requests only, with approval, until Seerr ships Lidarr support. |
| **qBittorrent** | Download client, and the only service whose traffic is forced through the VPN. The *arrs used to share its network namespace; they reach indexers through gluetun's HTTP proxy now. |
| **Plex** | Media server / playback, GPU-transcoded. Deliberately *not* behind the SSO gate -- see "Authentik integration patterns." |
| **Navidrome** | Music streaming (Subsonic API) -- a dedicated music server, since Plex is only "fine" at it. |
| **Feishin** | Alternative web client for Navidrome with a full-screen now-playing view (art, queue, synced lyrics, visualizer). Served at `navidrome.<domain>/feishin`, on the Navidrome hostname on purpose: the browser then calls Navidrome same-origin, so the one Authentik session covers both and no CORS setup is needed. Pinned to Navidrome (`SERVER_LOCK`), so people just sign in with their Navidrome account. |
| **Tautulli** | Plex watch-history/stats. |
| **Homer** | The dashboard -- one page linking to everything else. |
| **Organizarr** | Custom-built settings hub for the `*arr` apps -- see below. Admin tier. |
| **ByParr** | Solves Cloudflare's JS challenge for the public indexers that would otherwise fail in Prowlarr. No UI, internal API only. |
| **PinePods** | Podcasts, reading the existing library off disk rather than re-downloading it. Household tier, native OIDC. See "Podcasts (PinePods)". |
| **Tdarr** | Transcoding pipeline, GPU-accelerated. See "Transcoding". |
| **Beets** | Music tagging and organisation before Navidrome ever sees a file. No web UI worth exposing. |
| **Flood** | A second web UI for qBittorrent, beside its own rather than replacing it. See "Flood". |
| **copyparty** (`files`, `browse`) | File access over the web: `files` read-write over the media and storage roots, `browse` read-only over media. Both Authentik-gated. |
| **Ollama, Open WebUI** | Local LLM inference on the GPU and its browser front end. Nothing leaves the network. See "Local AI". |
| **ComfyUI** | Local image generation on the GPU, started on demand and bound to loopback. See "ComfyUI". |
| **CrowdSec** | Behavioural intrusion prevention. Reads Traefik's access log, decides who is misbehaving, and a Traefik plugin bouncer enforces it. See the bouncer notes in `traefik/dynamic/dynamic.yml`. |
| **Suricata** (+ `suricata-exporter`) | Network IDS on the host interface, with its findings exported as Prometheus metrics. |
| **ClamAV** (+ `antivirus-exporter`) | Alert-only malware scanning for completed downloads and the Copyparty upload drop. |
| **Home Assistant** | Optional home automation on the host network for LAN discovery, including local OpenEVSE metrics and control. Native authentication; no Authentik forward-auth. |
| **Scrutiny** | Optional SMART disk-health history and dashboard. Authentik-gated and limited to explicitly configured block devices. |
| **blackbox-exporter** | Probes endpoints from outside the app, including the origin certificate's expiry, so a broken cert alerts before a browser finds it. |
| **Prometheus, Grafana, cAdvisor, node-exporter** | Metrics: host, per-container, and dashboards. |
| **Loki, Promtail** | Log aggregation -- searchable logs across every container, alongside the metrics. |

Two more pieces live *outside* Docker entirely, as host systemd services,
for disaster-recovery reasons explained further down: a web terminal
(`ttyd`) and a second, independent Cloudflare Tunnel that only does SSH.

## Architecture

**Ingress.** Web apps come in through the Cloudflare Tunnel, an
outbound-only connection from `cloudflared` to Cloudflare's edge, so none of
them needs a port forwarded. Cloudflare terminates TLS and forwards matching
hostnames to `cloudflared`, which hands everything to Traefik on port 80.
Traefik does all the actual host-based routing from there. The router does
forward a few ports on purpose: one to Traefik so Plex can stream without the
tunnel (see "TLS certificates"), and game server ports.

**Networks.** Two Docker overlay networks separate "things Traefik needs
to reach" from "things that should never be directly reachable by
anything except a specific trusted peer":

- `edge` -- external, attachable. Traefik, most apps, and the two
  standalone (non-Swarm) compose stacks all join this.
- `internal` -- Swarm-only, not attachable from outside. Postgres,
  Redis, the socket proxy, and anything that handles a trust-sensitive
  header (see Grafana/Navidrome below) live here instead, reachable
  only by other things also on `internal`.

**The Docker socket.** Only `docker-socket-proxy` ever touches the real
`/var/run/docker.sock`, and even then read-mostly: enough permission
bits for Traefik to discover services, Portainer to manage the stack,
Diun to enumerate image references, and Promtail to read container logs
-- nothing more. Everything else that would normally need direct socket
access (Traefik's provider, Portainer, Diun, Promtail) talks to the
proxy over `internal` instead. `DISTRIBUTION` is off: it existed only
so Watchtower could ask registries for digests, and Diun queries
registries directly over the internet rather than through the proxy. cAdvisor is the one deliberate
exception -- its per-container metrics need the real socket, so it's
kept internal-network-only and read-only-mounted to limit the blast
radius.

## Who can reach what: the access tiers

Being logged in is not the same as being allowed everywhere. Every gated
hostname resolves to an Authentik *application*, and each application
carries policy bindings naming the groups allowed through. Applications
use `policy_engine_mode = any`, so bindings are OR'd: `Admin` is bound
alongside each tier group rather than inheriting, which means an admin
never needs membership in the narrower groups.

| Tier | Group(s) bound | Apps |
| --- | --- | --- |
| Infrastructure | `Admin` | Portainer, Traefik dashboard, web terminal, Pi-hole, Organizarr, Hermes dashboard, Syncthing GUI, Cleanuparr*, Suwayomi, Tidarr, FluxCP |
| Media management | `Admin`, `Contributor` | Prowlarr, Sonarr, Radarr, Lidarr, LazyLibrarian, Bazarr, qBittorrent |
| Monitoring | `Admin`, `Metrics` | Grafana, Prometheus, Tautulli, Scrutiny |
| Household | none (domain-level) | Seerr, Navidrome, Feishin, Homer, files, browse, Zork |
| Family requests | `Admin`, `Contributor`, `Family` | Ombi (music requests) |
| Not forward-auth gated | see below | Plex, Audiobookshelf, Immich, Mattermost, PinePods, Open WebUI, Cleanuparr, ntfy |

*Cleanuparr is bound to `Admin` like the rest of that row, but reaches it
through its own OIDC login rather than the forward-auth gate. The group
binding still decides who gets in; only the mechanism differs.

`Contributor` is for someone who genuinely helps run the library: they
can add indexers, manage every `*arr` app, and see the download queue.
`Metrics` is deliberately separate rather than folded into
`Contributor`, so dashboards can be handed out without library access
and vice versa; add a person to both if they need both. Tautulli in
particular exposes household viewing history, which is not something a
library helper automatically needs.

Organizarr stays `Admin` even though it is an `*arr` tool: it can
rewrite authentication settings and download-client credentials across
every connected app, which is a different kind of power from managing a
library.

The household tier has no dedicated application at all, so those
hostnames fall through to the domain-level provider, which has no policy
bindings: any authenticated user gets in.

The last row is the one this table would otherwise hide, and it covers
most of what the household actually uses. Plex, Audiobookshelf, Immich
and PinePods never see the forward-auth gate at all, because their native
apps cannot complete a browser login redirect. Their access is decided by
Plex's own account system, or by native OIDC against the same Authentik
groups. So "who can reach Plex" is not answered anywhere in the table
above, and adding `authentik@file` to make it consistent would break
every client. See "The apps that are not forward-auth gated".

**Why the media-management tier moves as a block.** The `*arr` apps each
have an interactive/manual search that queries the same indexers Prowlarr
does and renders raw release titles, and qBittorrent lists every download
by name. Gating Prowlarr alone would leave six other doors to exactly the
same content, so the tier is drawn around the exposure rather than around
individual apps.

Two things this does *not* do:

- It does not touch internal traffic. Prowlarr pushing indexers to
  Sonarr, Bazarr querying Radarr, Organizarr reading every app's
  config -- all of that is container-to-container over the `edge`
  network and never passes through Traefik or Authentik. Gating a
  hostname only affects a browser arriving from outside.
- It does not hide the tiles. Homer renders the same dashboard for
  everyone, so lower-tier users still see links they cannot open and get
  an Authentik denial on click. The gate holds either way; it is
  cosmetic.

To move an app between tiers, add or remove a policy binding on its
Authentik application. Nothing in this repo or in Traefik changes, since
every gated router uses the same `authentik@file` middleware regardless
of tier -- which is exactly why the split is written down here.

## Authentik integration patterns

Not every app authenticates the same way -- this stack actually uses
three different patterns, chosen per app based on what it supports:

1. **Forward-auth gate (most apps).** Traefik's `authentik` middleware
   calls out to Authentik's outpost before proxying the request; an
   unauthenticated request gets redirected to login before it ever
   reaches the app. This is the default for everything -- Sonarr,
   Radarr, Pi-hole, Prometheus, Traefik's own dashboard, etc.

2. **Header-trust / auth-proxy (Grafana, Navidrome).** Some apps support
   trusting an externally-supplied identity header instead of doing
   their own login. Traefik's forward-auth check still runs first, and
   on success injects `X-authentik-username` (plus email/name) into the
   request; the app reads that header and auto-provisions a real,
   separate account per person -- actual per-user playlists/dashboards/
   history, just with one shared login. This only works because these
   apps also live on `internal`, not `edge`, so nothing except Traefik
   can reach them directly -- and because every router in front of them
   either runs forward-auth (which overwrites the header) or strips it.
   Traefik forwards whatever headers the client sent, so a router that
   skips forward-auth passes a forged `X-authentik-username` straight
   through from the trusted subnet. Navidrome's `/rest` route requires
   `strip-authentik-identity` for this reason.

3. **Real OIDC (Portainer).** A few apps get a dedicated Authentik
   OAuth2/OpenID provider + application (separate from the outer
   forward-auth gate) and do an actual login redirect into Authentik.
   Worth knowing if you set this up yourself: an OAuth2 group claim
   isn't automatically the same as an app's own "administrator" role --
   Authentik needs a custom `groups` scope mapping, and the target
   app's OAuth settings need an explicit "auto-assign admin rights to
   this group" option pointed at it, or every login just re-provisions
   a plain user.

The `default-authentication-login` stage keeps Authentik's browser SSO
session for one day. Selecting **Remember me on this device** adds 29
days, for a 30-day total. During that window each app still receives its
own audience-bound token, but redirects through Authentik without another
password/MFA challenge. The setting applies to new login sessions; an
existing session-only cookie is not made persistent retroactively.

**What's deliberately *not* gated:** Plex, and Navidrome's `/rest/*`
Subsonic API path. Native mobile/TV/car apps can't complete a
browser-redirect SSO challenge -- there's no browser to bounce through --
so both instead authenticate with their own app-level credentials
(Plex's own account system; a per-person password set once inside
Navidrome). Traefik splits Navidrome's single hostname on
`PathPrefix(/rest)` specifically to carry this off: the web UI goes
through the normal SSO gate, the API path doesn't. The API router
carries `strip-authentik-identity` instead, because Navidrome honours
`X-authentik-username` on `/rest` too: without it, anyone on the
internet could send that header and be signed in as any user, no
password.

## VPN-routed download & indexer traffic

The VPN container is [gluetun](https://github.com/qdm12/gluetun). It
replaced `bubuntux/nordvpn`, which was archived upstream; that image's
own boot log advised migrating to `bubuntux/nordlynx`, but that project
has since been archived too, so following its advice would have swapped
one dead project for another. gluetun is actively maintained, speaks
NordVPN's WireGuard (NordLynx) directly, and supplies the LAN proxy
below without a second container. The underlying transport did not
change in the migration -- the old setup already ran NordLynx, so the
same WireGuard private key carried straight over.

qBittorrent's traffic is forced through the VPN via
`network_mode: service:vpn-client` -- Docker Swarm has no equivalent of
sharing another container's network namespace, which is *the* reason
`docker-compose.download.yml` exists as a separate, non-Swarm compose
stack (see "Why the stack is split across compose files" below).

### Why only qBittorrent is behind the VPN

qBittorrent is the only container in the namespace. Prowlarr, Sonarr,
Radarr and LazyLibrarian are ordinary swarm services that reach indexers
through gluetun's HTTP proxy instead. That split is deliberate, and it is
drawn around what the VPN is actually for.

The exposure the VPN exists to cover is *swarm participation*: monitoring
outfits join swarms and log peer IPs. That is qBittorrent alone. None of
the *arrs joins a swarm, announces, or connects to a peer; they make
HTTPS requests to indexer sites and fetch `.torrent` files. The
residual exposure there is that your ISP can see TLS SNI to indexer
domains and the indexer sees your residential IP, which is a different
category of thing from sharing a file.

Against that, putting a whole container behind the VPN costs you three
things, and the *arrs paid all three for no benefit:

- **Indexers treat VPN ranges worse.** Cloudflare challenges VPN and
  datacenter ranges far harder than residential ones, and a number of
  public indexers block known exit ranges outright rather than merely
  challenging them. Exit IPs are shared, so somebody else's abuse becomes
  your ban with no visibility into why.
- **It was all or nothing.** A container behind the VPN routes
  *everything*, so Sonarr's and Radarr's TVDB/TMDB lookups -- artwork,
  episode lists, release dates, none of it remotely sensitive -- were
  exposed to exactly those rate limits and blocks, with no way to send
  the metadata one way and the searches another.
- **A reconnect took them all down.** Everything sharing the namespace
  dies when gluetun is recreated, so a server rotation or an image bump
  was a four-app outage instead of a one-app one.

The proxy keeps the part that was worth having and drops the rest. All
four apps are pointed at it, so indexer traffic still exits through the
tunnel, but the coupling is gone: a gluetun reconnect no longer touches
them, and each app decides for itself what to send through the proxy and
what to send direct. Setup and exact values are in "Pointing the *arrs at
the VPN proxy".

Cloudflare-protected indexers need both halves on the same route. The
`cf_clearance` cookie a solver obtains is bound to the solving IP, so
ByParr and Prowlarr's follow-up request both use gluetun's
proxy. A solver tag selects the browser; global proxy settings keep every
request on the same VPN exit.

### What actually keeps the torrent traffic covered

Verify this by observation rather than only reading configuration. All of
this concerns qBittorrent, since that is the only thing joining swarms.

| Check | State |
|---|---|
| qBittorrent egress | The gluetun exit, not the house IP |
| Kill switch | `-P OUTPUT DROP`; the only public destination allowed off-tunnel is the WireGuard endpoint |
| IPv6 | None in the namespace, so that leak class cannot exist |
| DNS | `127.0.0.1`, gluetun's resolver, forwarding to NordVPN inside the tunnel |
| Anonymous mode / encryption | On, encryption forced |
| UPnP | Off |
| Namespace restarts | `vpn-watchdog.sh` restarts every `service:vpn-client` member when the exit IP changes |

The routing is worth understanding, because the main table looks wrong at a
glance. Its default points at the docker gwbridge, not the tunnel. Policy
rule 101 is what matters: everything without the WireGuard fwmark goes to
table 51820, whose default is `tun0`. If `tun0` dies that table empties,
traffic falls through to the gwbridge, and the firewall drops it. It fails
closed.

Two hardening changes on top of that:

**qBittorrent is bound to `tun0`** (`Session\InterfaceName`, set through the
WebUI API so it persists rather than being overwritten on shutdown). Nothing
inside qBittorrent previously knew about the VPN; it was protected purely by
the namespace and the firewall. Binding means that if those rules are ever
rebuilt wrong, qBittorrent refuses to use another interface instead of
quietly using it. It fails in the safe direction: no `tun0`, no peers.

**The exit is pinned to specific servers** via `COMMON_VPN_SERVERS` /
`SERVER_HOSTNAMES`. Only `SERVER_COUNTRIES` was set before, so gluetun drew a
new server, and a new exit IP, on every container start. Since ByParr solves
Cloudflare challenges through this tunnel and `cf_clearance` is bound to the
solving IP, every restart invalidated the cached clearance. It self-heals,
but pinning removes the churn. Use several hostnames rather than one: gluetun
picks among them, so a single entry means a dead server takes the tunnel down
and the kill switch stops everything behind it.

Note the endpoint IP and the exit IP differ: a pinned server's WireGuard
endpoint and the address you actually appear from are two different hosts on
NordVPN's side. Pinning stabilises which server you land on, not an address
equal to the endpoint, so check the observed exit with
`docker exec vpn-client wget -qO- https://api.ipify.org` rather than reading
it off the firewall rule.

`connection_status: firewalled` in qBittorrent is expected and not a fault:
NordVPN does not offer port forwarding, so inbound connections are
impossible and only outbound ones are made. It affects speed, never safety.

Things deliberately not done, because they are oversold: protocol encryption
does not hide you from peers in a swarm, it defeats ISP shaping, and it is
already on. Anonymous mode hides the client fingerprint, not the address. IP
blocklists sound protective but monitoring outfits rotate faster than the
lists. Moving off port 6881 buys nothing behind a VPN.

### Cloudflare-blocked indexers: ByParr

Some public indexers sit behind Cloudflare's JS challenge and simply fail in
Prowlarr. **ByParr** drives Camoufox, a patched Firefox, solves the
challenge, and returns the `cf_clearance` cookie. Prowlarr supports this
natively: **Settings -> Indexers -> Indexer Proxies -> + -> FlareSolverr**
(the proxy *type*, which ByParr's `/v1` API is compatible with), host
`http://byparr:8191`, tag `byparr`, then apply that tag to only the indexers
that need it. Tagging everything routes every search through a browser for
no reason.

**The solver and Prowlarr must share an exit IP.** Cloudflare binds
`cf_clearance` to the address that solved the challenge, so if the solver
and Prowlarr leave by different routes the cookie is rejected on first use.
Both go through gluetun: ByParr via `PROXY_SERVER`, Prowlarr via its global
proxy. This is why Prowlarr's global proxy must stay enabled and why public
indexer hostnames must never appear in its bypass list.

#### Why FlareSolverr was removed

FlareSolverr ran alongside ByParr until it was found to be leaking. It is
gone rather than kept as a fallback, and the reason is worth recording
because the failure was invisible.

Asking each solver to fetch an IP echo and comparing the answer against the
gluetun exit:

| Solver | Mechanism | Result |
|---|---|---|
| ByParr | `PROXY_SERVER` env | VPN exit, 8 of 8 |
| FlareSolverr | `PROXY_URL` env | house IP, 8 of 9 |
| FlareSolverr | explicit per-request `proxy` | house IP, 3 of 4 |

FlareSolverr reads the variables, they are present in its process, and its
source consumes them. It still mostly exited direct. The pattern was that
the first request after an idle period was proxied and reused ones were not,
which points at its browser-instance pooling handing back a driver built
without the proxy. Neither mechanism was reliable, which made it both an IP
leak and a guaranteed `cf_clearance` mismatch.

**Both solvers reported `Success` while exiting from the wrong address.** Any
future check of solver proxying has to compare the observed egress IP; the
success flag proves nothing. That is the durable lesson here.

`scripts/solver-probe.py` went with it. It asked both solvers for the same
five 1337x mirrors on a timer, which meant FlareSolverr's half left from the
house IP, at the site the rest of the stack tunnels away from. Its own
docstring warned that this load pattern is what gets an address blocked.

#### Where the numbers come from

`scripts/prowlarr-indexer-metrics.py` is the measurement. Prowlarr already
records every RSS poll and every search with a success flag, a timestamp and
an elapsed time, per indexer. Reading those costs nothing, adds no load, and
cannot provoke a block. Solver attribution comes from the indexer's tag.

```
1337x            solver=byparr   321/322   99.7%
EZTV             solver=byparr     20/20  100.0%
The Pirate Bay   solver=none     274/274  100.0%
TorrentDownload  solver=none     274/274  100.0%
Nyaa.si          solver=none       62/62  100.0%
```

The deleted probe measured the wrong thing three ways, which is worth
keeping in mind before writing another one: it fetched homepages while
Prowlarr fetches search pages with parameters and reuses sessions; it only
targeted 1337x mirrors, so it largely measured one site's Cloudflare
configuration rather than solver capability; and it generated the load it
measured.

Attribution follows the tag, so if a second solver is ever added, retagging
an indexer moves its future traffic across. Leave one site on solver A for a
week, switch to solver B for a week, compare the 24h success rates. Same
site, same query mix, real traffic, one variable. That is a fair experiment,
unlike running two solvers on different indexers at once, which compares the
sites rather than the solvers.

One caveat the collector reports on itself: it pages backwards through
history until it reaches the window edge, and if it hits the page cap first
the counts cover less than 24h and every rate is wrong.
`mediastack_prowlarr_metrics_window_complete` is 0 when that happens and
`ProwlarrMetricsWindowTruncated` alerts on it, rather than letting a partial
window read as a whole one.

It runs inside a container rather than under systemd directly, unlike most
collectors here: Prowlarr is only addressable on the `edge` overlay, which
is not attachable from the host.

#### Other notes

ByParr is unreliable against Cloudflare Turnstile, as FlareSolverr was;
when an indexer stays broken with the tag applied, this is usually why.

It carries a memory limit, and is the only service here that needs one:
every request spawns a browser, and that is the one workload in this stack
that can run away.

For private trackers, check whether the tracker offers a real API or Torznab
endpoint before reaching for a solver. "Blocked by Cloudflare" often just
means the indexer definition is HTML-scraping a site that has a sanctioned
API, and the API path does not break every time the challenge changes.

### Using the VPN as a proxy from the rest of your LAN

gluetun exposes an authenticated HTTP proxy (CONNECT-capable, so HTTPS
works through it) on port 8888. Anything on your LAN pointed at it exits
through the VPN, which makes the tunnel usable from a laptop, phone, or
a single browser profile without installing a VPN client on that device.

It is published at `${COMMON_LAN_IP}:8888`, deliberately bound to this
host's LAN address rather than `0.0.0.0`: a proxy has no business
listening on every interface on the box. Credentials live in
`secrets/httpproxy_user.txt` and `secrets/httpproxy_password.txt`
(generated by `scripts/init-secrets.sh`) and are not optional --
an unauthenticated proxy is an open relay for anything that can reach
the port. Unauthenticated requests get a 407.

Point a client at `http://<user>:<password>@<COMMON_LAN_IP>:8888`, or
configure host/port plus credentials in your OS or browser proxy
settings. To confirm it is working:

```bash
curl -x "http://<user>:<password>@<COMMON_LAN_IP>:8888" https://ipinfo.io/json
```

The reported IP and city should be the VPN exit, not your ISP.

Note that this shares the tunnel with qBittorrent and the indexer
searches. It is a convenience path for occasional use, not a second
independent VPN connection.

Two consequences worth knowing if you extend this:

- Anything sharing `vpn-client`'s namespace has no independent network
  identity of its own -- one IP, differentiated only by port. Docker
  network aliases paper over this from the outside: `vpn-client`'s
  `networks.edge.aliases` registers `qbittorrent`/`sonarr`/`radarr`/
  `lazylibrarian` as additional names for that same IP, so everything
  *else* on `edge` (Traefik, Organizarr, Prowlarr's stored connections)
  addresses each app by its own natural name, same as if it had a real
  container of its own.
- *Inside* the shared namespace, that trick doesn't apply -- services
  there reach each other over `localhost`, not by name or alias. This
  is exactly why Sonarr/Radarr's own qBittorrent download-client host
  is `localhost:8080`, not `qbittorrent:8080`, even though everything
  outside the namespace uses the latter.

## Why the stack is split across compose files

Docker Swarm can't do everything this stack needs. Anything that hits one
of its limitations lives in its own standalone compose file: GPU access,
`network_mode: host`, sharing another container's network namespace, or
explicit host-device access.

| File | Runs as | Why it's separate |
|---|---|---|
| `docker-stack.yml` | Swarm stack (`docker stack deploy`) | Everything that doesn't hit a Swarm limitation |
| `docker-compose.download.yml` | Standalone compose | qBittorrent's traffic is forced through NordVPN via `network_mode: service:vpn-client` -- Swarm has no equivalent of sharing another container's network namespace. It is the only app that needs it; everything else uses gluetun's HTTP proxy and lives in the Swarm stack |
| `docker-compose.plex.yml` | Standalone compose | NVIDIA GPU reservation (`deploy.resources.reservations.devices`) and the plain `devices:` key are ignored/unsupported by `docker stack deploy` |
| `docker-compose.tdarr.yml` | Standalone compose | Same GPU reason as Plex: transcoding needs the NVIDIA runtime |
| `docker-compose.ai.yml` | Standalone compose | Same GPU reason again: Ollama runs inference on the card |
| `docker-compose.comfyui.yml` | Standalone compose | GPU reservation again, and it is started only when wanted |
| `docker-compose.dns.yml` | Standalone compose | Pi-hole needs `network_mode: host` to answer DNS on the real host ports, which Swarm has no equivalent for |
| `docker-compose.ids.yml` | Standalone compose | Suricata needs `network_mode: host` plus `cap_add` to see the physical interface; an IDS that cannot see `eno1` is pointless |
| `docker-compose.home.yml` | Generated standalone compose | Home Assistant needs host networking for LAN discovery; Scrutiny needs explicit SMART device mappings. The generated file grants only the devices listed in `SCRUTINY_DEVICES` |

The standalone files join the same `edge` overlay network as the Swarm
stack (created once, attachable) so Traefik can still route to them --
via static entries in `traefik/dynamic/dynamic.yml`, since Traefik's
Docker provider in `swarmMode` doesn't auto-discover plain containers
by label.

### Deployment tiers

Standalone components are opt-in through
`COMMON_DEPLOYMENT_COMPONENTS`; unsupported hardware is never required
merely to restore the stack:

| Deployment | Suggested value |
|---|---|
| VPS or Swarm-only host | `stack` |
| Media host without GPU | `stack download` |
| GPU media host | `stack download plex tdarr ai` |
| Home-network services | add `dns ids home` |
| Optional applications | add `audiomuse hermes i2p` as needed |

`scripts/deploy.sh configured` deploys exactly that list. Individual
components remain independently deployable (`scripts/deploy.sh plex`, for
example). `COMMON_RECOVERY_COMPONENTS` separately lists standalone stacks
that systemd should re-apply after reboot; Swarm reconciles `stack` itself.
GPU, host-network IDS, router, and bridge tooling therefore remain optional
instead of becoming VPS dependencies.

### Home Assistant, OpenEVSE, and Scrutiny

The optional `home` component runs both services:

```bash
# Whole disks/controllers only; never partitions.
SCRUTINY_DEVICES="/dev/sda,/dev/sdb"
COMMON_DEPLOYMENT_COMPONENTS="stack home"
COMMON_RECOVERY_COMPONENTS="home"

./scripts/bootstrap.sh
./scripts/deploy.sh home
```

`docker-compose.home.yml` is generated and ignored. Scrutiny gets
`SYS_RAWIO`, `DAC_OVERRIDE` for its bind-mounted stores, `/run/udev`
read-only, and only configured devices. An NVMe controller path such as
`/dev/nvme0` also adds `SYS_ADMIN`; SATA/SAS disks do not. It never receives
`privileged: true` or all of `/dev`. Its UI is
`scrutiny.<domain>` behind an Admin- and Metrics-bound Authentik proxy
provider, same tier as Grafana/Prometheus/Tautulli.

Home Assistant Container uses host networking so Zeroconf/mDNS reaches LAN
devices. It receives no host devices and no privileged mode for OpenEVSE.
Complete first-user setup at `http://<server-lan-ip>:8123`, then in
**Settings -> System -> Network -> HTTP server** enable reverse-proxy use
and trust only `COMMON_DOCKER_GWBRIDGE_SUBNET`. Traefik reaches this
host-network service through that bridge, so Home Assistant sees Traefik's
bridge address rather than its `edge` overlay address. Its public route is
`home.<domain>` and uses Home Assistant's native authentication;
forward-auth would break mobile apps, webhooks, and API clients.

For an OpenEVSE running official Wi-Fi firmware, use **Settings -> Devices
& services -> Add Integration -> OpenEVSE**. Same-LAN discovery advertises
`_openevse._tcp.local.`; otherwise enter charger IP or hostname. Integration
provides charging state, voltage, current, power, session/lifetime energy,
temperatures, faults, charge-rate control, and pause/resume. Add energy
sensor to Home Assistant's Energy dashboard. No cloud account is required.

Create explicit Cloudflare tunnel DNS routes for `home.<domain>` and
`scrutiny.<domain>`.

Home Assistant still carries no forward-auth gate, for the reason above,
but can optionally offer Authentik SSO as a native login option instead:
an OAuth2/OIDC application (`Home Assistant OIDC`, no group binding of
its own) plus the community `hass-oidc-auth` custom component (HACS),
not a Traefik change. That component maps its own `roles.admin`/
`roles.user` config to the `Admin`/`Family` Authentik groups; anyone
outside both gets rejected at login (`user_not_in_group`), which is what
actually limits who can SSO in, since the Authentik application itself is
unbound. The component only has two roles, admin and full-control user;
there is no automatic mapping to Home Assistant's built-in read-only
group. A `Family` login lands as a full-control user on first sign-in --
demote each one afterward under **Settings -> People -> Users** to the
`Read Only` group by hand. Home Assistant only applies the mapped role at
account creation, never on later logins, so that demotion is a one-time
step per person, not a recurring chore.

### Zork

A browser-playable Zork I/II/III -- the same "log in and get the game
instead of a shell" trick as a Unix account with Zork for a login shell,
just over `ttyd` (the same tool the host terminal service uses) instead
of SSH. Local image, built by `stack` in `deploy.sh`, same pattern as
PinePods above.

Story files come from Microsoft and Activision's November 2025
MIT-licensed release of the original ZIL source
(`github.com/historicalsource/zork{1,2,3}`); `zork/Dockerfile` downloads
each repo's pre-built `COMPILED/zorkN.z3` from a pinned commit and
checksums it, so no ZIL compiler is needed at build time.

One image, four services (`zork-landing`, `zork-1`, `zork-2`, `zork-3`):
a static landing page (`zork/landing/index.html`) at `zork.<domain>/`
picks the game, and each game is an otherwise-identical `ttyd`+`frotz`
container answering its own path under that same hostname --
`/i`, `/ii`, `/iii` -- via `ttyd`'s `-b/--base-path`. Roman numerals nest
as literal string prefixes (`/i` is a prefix of both `/ii` and `/iii`),
so all four routers (the landing page included) need an explicit
`priority`, same fix as `komga-claim` -- Traefik's own default for the
landing page's bare `Host()` rule turned out to be 25, which beat two of
the three game routers and 404'd them through nginx. Confirmed against
Traefik's `/api/http/routers`, not assumed; do not remove any of these
priorities on the assumption the rule-length default is good enough.

Gated by `authentik@file` with no dedicated application or group
binding -- any authenticated household account can play. It is a game;
there is no reason to keep it away from the `Family` accounts the way
the media-management tier is.

The three game terminals share a green-phosphor theme (`x-zork-theme` in
`docker-stack.yml`) matching the landing page's CSS, passed to `ttyd` as
a `-t theme={...}` xterm.js `ITheme` JSON blob. Deliberately no `-t
fontFamily=...` alongside it: a client without a pinned custom font
installed degrades xterm.js's cell-metrics measurement to a 0-size grid
-- a blank screen that still silently accepts keystrokes -- exactly the
bug the host terminal service's own font pin caused before it was
removed (see `systemd/ttyd.service`). Color is safe to override; font
is not, unless the font is one every client is guaranteed to have.

Create an explicit Cloudflare tunnel DNS route for `zork.<domain>`, same
as every other hostname.

## Before you start

- **A domain**, added to a Cloudflare account with nameservers pointed
  there. This stack has no wildcard DNS record by design -- each
  hostname gets its own explicit CNAME via `cloudflared tunnel route
  dns` (see Setup order), so pick your subdomains as you go.
- **Backblaze B2** (or your own S3-compatible target): account + bucket
  created for off-site backups.
- **NordVPN**: your WireGuard (NordLynx) private key, from the manual-setup
  section of your NordVPN dashboard. An account access token is no longer
  used -- gluetun speaks WireGuard directly rather than driving NordVPN's CLI.
- **Plex**: an account, ready to grab a claim token at deploy time
  (they expire in ~4 minutes).
- Docker Engine + Compose plugin, `cloudflared` CLI for one-time tunnel
  setup (`yay -S cloudflared` or the static binary from Cloudflare).
- **Pin image tags before first deploy.** A handful of images are
  pinned deliberately (Traefik, Postgres, Authentik) because a version
  jump there breaks config syntax or data compatibility -- see
  `scripts/check-pinned-versions.sh` and the `is-it-new` pattern in the
  comments near those services before bumping them. Everything else is
  on `:latest`. `scripts/night-shift.sh` (weekly, Wednesday 04:30; install
  with `./scripts/install-units.sh night-shift`) updates them, checks each
  one came back and rolls back any that did not, then sends one ntfy note.
  Traefik, Authentik, the databases and Pi-hole are left out of that on
  purpose; Diun notifies you when one of those has a newer image and you
  decide. Check current tags yourself before
  first deploy rather than trusting `:latest` blindly.
- **Pi-hole vs systemd-resolved**: Pi-hole needs port 53. Check
  `sudo ss -tlnp | grep :53` -- if `systemd-resolved`'s stub listener is
  bound there, disable it (`DNSStubListener=no` in
  `/etc/systemd/resolved.conf`, then
  `sudo systemctl restart systemd-resolved`) before deploying Pi-hole,
  or it'll fail to bind.

## Setup order

Per-script usage is in [scripts/README.md](scripts/README.md).

```bash
cp .env.example .env
$EDITOR .env                       # fill in real values, including your domain

# Real per-deployment config (your domain, tunnel IDs) is git-ignored --
# copy these templates and fill in your own values:
cp cloudflared/config.yml.example cloudflared/config.yml
cp cloudflared/emergency-config.yml.example cloudflared/emergency-config.yml
cp homer/config.yml.example homer/config.yml
$EDITOR cloudflared/config.yml cloudflared/emergency-config.yml homer/config.yml

chmod +x scripts/*.sh scripts/*.py
./scripts/bootstrap.sh             # swarm, edge network, generated local config

# --- Cloudflare Tunnel (one-time) ---
cloudflared tunnel login
cloudflared tunnel create mediastack
# For each hostname you're routing. Current list, which is worth
# regenerating from the router rules rather than trusting this comment:
#   grep -ohE 'Host\(`[^`]+`\)' docker-stack.yml traefik/dynamic/dynamic.yml \
#     | sort -u
# As of writing: ai, alertmanager, audiobookshelf, audiomuse, auth, bazarr, browse,
# hermes, hermes-api, syncthing,
# cleanuparr, files, flood, grafana, i2p, immich, komga, lazylibrarian,
# home, lidarr, mylar3, navidrome, ntfy, ombi, organizarr, overseerr, pihole, plex,
# podcasts, portainer, prometheus, prowlarr, qbittorrent, radarr, seerr,
# scrutiny, suwayomi, tidarr, fluxcp, traefik-manager,
# sonarr, tautulli, tdarr, terminal, traefik, zork, and the bare domain for homer:
cloudflared tunnel route dns mediastack <sub>.yourdomain.com
# Grab the tunnel token for init-secrets.sh next: Cloudflare Zero Trust
# dashboard -> Networks -> Tunnels -> mediastack -> Configure -> copy token
# (or `cloudflared tunnel token mediastack`)

./scripts/init-secrets.sh          # prompts for Cloudflare/NordVPN/Plex values, generates the rest

./scripts/deploy.sh configured
```

`scripts/render-config.py` creates ignored deployment-local files from
tracked templates for Prometheus host-storage alerts, Diun's local-registry setting, CrowdSec's LAN
allowlist, router syslog forwarding, and Scrutiny device mappings. Edit
`.env` or a `.template`,
never the generated file. The Cloudflare Access SSH CA is also
deployment-specific and deliberately untracked; install the CA obtained
from your own Cloudflare Access organization directly into the host's
SSH trust configuration.

Existing deployments must merge new keys from `.env.example`; scripts reject
an old `COMMON_CONFIG_VERSION` with a complete missing-variable list rather
than rendering partial configuration. `bootstrap.sh` also creates the
antivirus state/upload directories and verifies ownership before Swarm sees
their bind mounts.

Then install the timers, which is a separate step people miss: see
"Every timer, in one place" under Backups. Without them nothing is backed
up, verified, or watched on a schedule.

## Podcasts (PinePods)

Podcasts live in PinePods rather than Audiobookshelf, which was never
built for them. The deciding feature is that PinePods reads **local
media**: `/mnt/Media/Podcasts` is mounted at
`/opt/pinepods/local-media`, and a folder there can be added as a
podcast. It reads ID3 tags for episode titles and picks up cover art
from the folder, so the existing hand-organised tree carries over
instead of being re-downloaded.

Existing podcast trees can remain flat and use episode numbers from each
show's RSS `itunes:episode` field. See "Reading the logs" for import
diagnostics.

Three services, following the Immich pattern of an app with its own
database and cache: `pinepods`, `pinepods-postgres` (18 -- `PGDATA` is
set explicitly because that image moved its data directory and the old
path produces overlay2 errors), and `pinepods-valkey`.

`PUID`/`PGID` come from `.env`; anything writing into a media tree should
run as its owning user rather than root.

Pattern 3 in "Authentik integration patterns": real OIDC configured in
its own UI, and **no** `authentik@file` middleware, because its mobile
apps hold long-lived sessions and cannot complete a browser redirect.
Same reasoning as Audiobookshelf, Immich and Plex.

Only `pinepods_db_data` is backed up. `pinepods_downloads` is
re-fetchable media and `pinepods_backups` is its own export directory.

One thing worth knowing: `SEARCH_API_URL` and `PEOPLE_API_URL` point at
services the PinePods project hosts. Podcast searches leave this network
when you use them. Browsing and playing what is already here does not.

`deploy.sh stack` builds a small local PinePods image. It keeps upstream
0.9.0 intact except for accepting optional subscription metadata. Upstream
sends `person_img: null` for hosts without artwork but its API declared that
field as a required string, causing HTTP 422 before the subscription reached
PostgreSQL. Podcast details can likewise have `categories: null`; the web UI
previously unwrapped that value and stopped before sending the add request.

### Importing a local podcast: two traps

Adding a folder is `POST /api/data/add_local_podcast` with `user_id`,
`directory_path` (the name as `list_local_directories` returns it) and
`podcast_name`, or the equivalent button in the UI. Two things reliably
go wrong.

**A single ID3 comment frame fails the whole podcast.** PinePods reads
`COMM` as the episode description and keeps the frame's
description-terminator NUL. Postgres rejects `0x00` in text, so the
episode insert fails and the podcast lands with zero episodes and a
`500 Database error: invalid byte sequence for encoding "UTF8": 0x00`.
It is not an encoding problem and re-encoding does not fix it: a COMM
frame always has that terminator, and it was reproduced with both
UTF-16 and UTF-8 frames. The fix is to remove the frame:

```bash
# strip COMM, backing every frame up to .comm-undo.json in the folder first
python3 scripts/podcast-comm-strip.py "/mnt/Media/Podcasts/<show>" --apply
# and to put them back
python3 scripts/podcast-comm-strip.py "/mnt/Media/Podcasts/<show>" --restore
```

Descriptions are worth keeping, so after importing, load them into
PinePods' own `episodedescription` column from that backup rather than
letting them disappear. Match on `episodeurl`, which is
`local:///opt/pinepods/local-media/<show>/<filename>`.

**MP4-container files import half-blind.** For `.m4a`/`.m4b`, PinePods
reads neither the duration nor the embedded cover: Heist's six episodes
arrived with durations of `739, 0, 765, 0, 0, 0` against real runtimes of
50 to 55 minutes, and no artwork at all, despite every file carrying a
~58 KB cover. MP3s are fine, which is why only this one show was
affected. Both are fixable after the fact, with `ffprobe` for the
durations and `scripts/podcast-extract-covers.py` for the art, writing
into `_artwork/` under the same UUID-named convention PinePods uses.

That is also what `_artwork/` is: PinePods' extracted cover cache, one
file per episode, which is why it holds thousands of UUID-named jpgs and
why it is not something to tidy up.

**Two other things about the API.** Requests go through nginx on 8040,
which times out at 60 seconds; a large import returns `504` while the
work is still running. The Rust API itself is on **8032** with no such
limit, so use `http://pinepods:8032` from inside `edge` for anything
long. And an import only inserts episodes that are new, so it will never
correct the titles of episodes already in the database. Retagging files
after they have been imported does nothing until those rows are updated
directly.


## Configuration that only exists in a UI

Most of this stack is declared in compose, and what is declared can be
rebuilt from this repo. The items below cannot. They are set through a
web UI or an external console, they live in a database or somebody else's
service, and a rebuild that only replays this repo comes back missing
them.

The column that matters is the last one. Anything not backed up has to be
rebuilt from memory.

| What | Set where | Stored in | Off-site backup |
|---|---|---|---|
| Providers, applications, outposts, policy bindings, the Google source | Authentik UI | `postgres_data` | yes |
| Audiobookshelf OIDC, users, libraries, per-user tag scoping | Audiobookshelf UI | `audiobookshelf_config` | yes |
| Immich OIDC and admin account | Immich UI | `immich_db_data` | yes |
| Cleanuparr OIDC (see the redirect-url trap below) | Cleanuparr UI | `cleanuparr_config` | yes |
| Cleanuparr queue and seeding rules (see "Cleanuparr rules") | Cleanuparr UI / API | `cleanuparr_config` | yes |
| Portainer admin account and OAuth | Portainer UI | `portainer_data` | yes |
| Plex claim, libraries, custom access URLs | Plex UI / API | `plex_config` | yes |
| Plex remote streaming: "Limit remote stream bitrate" 8 Mbps 1080p, "Internet upload speed" 12 Mbps. The WAN uplink tops out near 16 Mbps, and one untouched 4K stream is most of it | Plex UI (Remote Access) / `:/prefs` | `plex_config` | yes |
| Plex webhook to Bazarr, `http://bazarr:6767/api/webhooks/plex?apikey=...`. Use the service name: a container-id hostname dies with the container | Plex account settings | plex.tv | no |
| Indexers, connections, root folders, quality profiles | each *arr UI | `<app>_config` | yes |
| VPN proxy for indexer traffic (see below) | each *arr UI | `<app>_config` | yes |
| Seerr's Plex link and service connections | Seerr UI | `seerr_config` | yes |
| qBittorrent WebUI credentials and settings | qBittorrent UI | `qbittorrent_config` | yes |
| qBittorrent global upload limit, 256 KiB/s, so seeding cannot starve remote Plex streams on the small uplink | qBittorrent UI / API | `qbittorrent_config` | yes |
| Navidrome users | Navidrome UI | `navidrome_config` | yes |
| AudioMuse-AI media-server link, admin login, API token, analysis | AudioMuse UI (setup wizard) | `.appdata/audiomuse/postgres` | yes |
| Navidrome plugin enablement and its AudioMuse URL/token | Navidrome UI | `navidrome_config` | yes |
| Ombi admin, Lidarr link, header auth, default roles and limits | Ombi UI | `.appdata/ombi` | yes |
| Komga OIDC client id/secret (`.appdata/komga/application.yml`, git-ignored) | hand-written file | `komga_config` | yes |
| Komga libraries, per-user library access and age ratings | Komga UI | `komga_config` | yes |
| Mylar3 comic location, qBittorrent client, synced indexers | Mylar3 UI / Prowlarr app sync | `mylar3_config` | yes |
| Mylar3 ComicVine API key (search does nothing without it) | Mylar3 UI | `mylar3_config` | yes |
| Bazarr language profiles, provider list, provider credentials | Bazarr UI | `bazarr_config` | yes |
| Prowlarr custom indexer definitions (`Definitions/Custom/`) | hand-written file | `prowlarr_config` | yes |
| traefik-manager's own users, settings and OIDC | traefik-manager UI | `traefik_manager_data` | yes |
| Pi-hole blocklists and groups | Pi-hole UI | `pihole_config` | yes |
| Tdarr worker limits (the shrink flow and its libraries are regenerated by `scripts/tdarr-shrink-flow.py`) | Tdarr UI | `tdarr_configs`, `tdarr_server` | yes |
| CrowdSec machine and bouncer registrations | `cscli` | `crowdsec_config`, `crowdsec_data` | yes |
| ntfy accounts and tokens | `scripts/init-ntfy.sh` | `ntfy_data` | yes |
| **Open WebUI accounts and conversations** | Open WebUI UI | `open_webui_data` | **no** |
| **Cloudflare DNS records, tunnel routes, Access policies** | Cloudflare dashboard | Cloudflare | **no** |
| **Google OAuth consent screen, test-user allowlist** | Google Cloud console | Google | **no** |
| Router: port forwards, DDNS, wifi channel, syslog target | router UI / `nvram` | router nvram + `/jffs` | no, by choice |

The three in bold are the real exposure, and none of them is on this host,
so no backup here can cover them.

The router is a deliberate exception rather than an oversight. Its
settings are few and reconstructible from its own UI, and the one file
that would be tedious to retype -- `router/syslog-ng-remote.conf` -- is
kept in this repo. If the router is ever reset or replaced, the list to
redo is: the WAN 32443 -> ${COMMON_LAN_IP}:443 forward that carries Plex,
the Cloudflare DDNS script at `/jffs/scripts/ddns-start`, the 5GHz
channel pinned to 149/80 to stay off DFS, and the syslog drop-in.

Some of these are recoverable by rerunning something rather than by
remembering: ntfy has `scripts/init-ntfy.sh`, and the *arr apps get much
of their config from Recyclarr. The rest are genuinely manual.

### Pointing the *arrs at the VPN proxy

Sonarr, Radarr, Lidarr, LazyLibrarian, Bazarr and Prowlarr are swarm
services on the house IP; only qBittorrent shares gluetun's network
namespace (see "Why only qBittorrent is behind the VPN"). The apps send
outbound HTTP traffic through gluetun's authenticated proxy at
`${COMMON_LAN_IP}:8888`, so their indexer requests still exit through the
tunnel. Credentials are the ones in `secrets/httpproxy_user.txt` and
`secrets/httpproxy_password.txt`.

These apps store this in a database or config file rather than in
compose, which is why it is in the table above. Only the LazyLibrarian
bypass list is declared, and only because it has to be an env var.

**Sonarr / Radarr / Lidarr / Prowlarr** -- Settings -> General -> Proxy.
All four are Servarr apps and take identical values:

| Field | Value |
|---|---|
| Use Proxy | on |
| Proxy Type | HTTP(S) |
| Hostname | `${COMMON_LAN_IP}` |
| Port | `8888` |
| Username / Password | from `secrets/httpproxy_*.txt` |
| Bypass Proxy for Local Addresses | on |
| Ignored Addresses | `localhost,127.0.0.1,10.0.*,172.16.*,192.168.*,qbittorrent,prowlarr,sonarr,radarr,lidarr,lazylibrarian,bazarr,byparr,vpn-client` |

The ignored-addresses list is not redundant with bypass-for-local. These
apps reach each other by *service name* on the overlay, and a bare name
is not something the local-address check recognises, so without the names
listed explicitly Sonarr's calls to qBittorrent and Prowlarr would go out
to gluetun and come back. Slower at best, and the gluetun firewall can
refuse them outright.

### Prowlarr and Cloudflare solvers

Prowlarr's global proxy is enabled. Its bypass list contains only local
addresses and service names; public indexer hostnames never belong there.
Every ordinary indexer request therefore exits through gluetun.

ByParr uses gluetun as its upstream proxy via `PROXY_SERVER`, with a wrapper
reading `httpproxy_user` and `httpproxy_password` from Swarm secrets so
credentials stay out of the stack file and the service environment. This
shared egress is mandatory because Cloudflare binds `cf_clearance` to the IP
that solved the challenge, and it is verified: ByParr exited via the VPN in
8 of 8 samples.

FlareSolverr was removed for failing exactly this. See "Why FlareSolverr
was removed" above for the evidence. The rule that outlived
it: **verify a solver's observed egress IP, never its success flag**, because
a solver will report `Success` while exiting from the wrong address.

Settings -> Indexers -> Indexer Proxies contains `ByParr` (tag `byparr`).
Tag an indexer only when it needs a browser. The older `VPN` indexer-proxy
entry and tag remain harmless but redundant now that Prowlarr's global proxy
covers all external requests.

A challenge page (`cf-mitigated: challenge`) is solvable. Cloudflare error
1006 means the VPN exit itself is banned; restart `vpn-client` to select
another server, then let the solver obtain fresh clearance for the new IP.

<details>
<summary>Superseded per-indexer proxy design</summary>

The following records the previous design and why it was replaced. Do not
use it as current setup guidance.

### Why Prowlarr used per-indexer proxies instead of an app-level one

Prowlarr previously used the same app-level proxy until adding new
indexers became impossible. Every candidate failed with `Unable to
access <site>, blocked by CloudFlare Protection`, which is a message that
points at the wrong thing entirely.

The app-level proxy is all-or-nothing: every request leaves through the
VPN unless the hostname appears in Prowlarr's bypass list. The solvers,
FlareSolverr and ByParr, run as ordinary swarm services on the house IP
and have no such redirection. So for a Cloudflare-protected indexer the
solver would obtain a `cf_clearance` cookie from the house IP, Prowlarr
would then present that cookie from the VPN exit IP, and Cloudflare would
reject it, because `cf_clearance` is bound to the address that solved the
challenge.

The result was that a working indexer needed **two** things: a solver tag
*and* its hostname in the bypass list. The first is discoverable. The
second is invisible, and its absence produces an error naming Cloudflare
and the site rather than the proxy. Testing the combinations makes it
plain:

```
solver tag + hostname in bypass  ->  200  works
solver tag, NOT in bypass        ->  400  "blocked by CloudFlare Protection"
no solver tag, hostname in bypass->  400  needs the solver
```

So the model was inverted. The app-level proxy is off, and the VPN is now
opt-in per indexer:

- **Default: no proxy.** Prowlarr exits on the house IP, which is the
  same address the solvers use, so `cf_clearance` matches and Cloudflare
  indexers work with a solver tag alone. No bypass list to maintain, and
  no failure mode that lies about its cause.
- **Settings -> Indexers -> Indexer Proxies** holds three entries, each
  applied by tag: `FlareSolverr` (tag `flare`), `ByParr` (tag `byparr`),
  and `VPN`, an HTTP proxy pointing at `${COMMON_LAN_IP}:8888` with tag
  `vpn`. The FlareSolverr tag is `flare`, not `flaresolverr`; anything
  matching on tag names has to use the literal string.
- **Tag `vpn` unless a solver forces otherwise.** Turning the app-level
  proxy off makes the house IP the default, and left alone that would
  quietly move every previously-proxied indexer onto it. So the standing
  rule is the reverse of the mechanism: an indexer that does not need a
  Cloudflare solver gets the `vpn` tag, which is where it was before.
  Only indexers that need a solver stay on the house IP, and they have to,
  because that is where the solver runs.
- **Some indexers need the VPN to work at all**, where the ISP or the site
  blocks the house IP. `nyaa.si` is the current example: untagged it fails
  to connect, tagged `vpn` it returns 200.

Never put a solver tag and the `vpn` tag on the same indexer. That
recreates the original cookie mismatch on purpose, and it is the reason
the two rules above cannot be collapsed into one.

The tradeoff is worth stating plainly, because the fix could have gone the
other way. The requirement was only that the solver and Prowlarr share an
exit IP; routing the solvers through the VPN too would satisfy it equally.
Three things were measured rather than assumed:

- **VPN reputation is not the blocker here.** FlareSolverr solved
  `1337x.st` through the gluetun proxy in 12.6s, against 12.5s direct.
  The theory that commercial VPN ranges would fail Cloudflare where a
  residential IP passes did not hold for this site. Do not repeat it as
  fact without retesting.
- **ByParr ignores the `proxy` field.** It accepts the field, answers
  `Success`, and exits from the house IP regardless. Verified by asking
  it to fetch an IP echo through the proxy: house IP all three ways,
  where FlareSolverr correctly reported the gluetun exit. A solver that
  silently discards a proxy setting looks exactly like one honouring it,
  so any future check of this must confirm the egress address, never just
  the success flag.
- **FlareSolverr's inline credential form is broken.** `proxy: {"url":
  "http://user:pass@host:8888"}` returns no page. The working form is
  separate `username` and `password` keys.

So the real blocker is plumbing, not reputation: **Prowlarr has no field
to pass a proxy to its solver**, and FlareSolverr v3 dropped the global
proxy setting, so there is no way to tell the solver to use the VPN from
Prowlarr's side. Putting the solver in the VPN means putting its
*container* in gluetun's namespace, which is `network_mode:
service:vpn-client` and therefore compose-only, not a swarm service. That
is the reason 1337x sits on the house IP, and it is a solvable one: a
second FlareSolverr in `docker-compose.download.yml` alongside
qBittorrent, port 8191 added to `FIREWALL_INPUT_PORTS`, registered as a
second indexer proxy under its own tag.

Torrent traffic itself is unaffected either way: that is qBittorrent,
which is still entirely inside the VPN.

**On rolling the VPN exit IP.** `SERVER_COUNTRIES` is set with no pinned
server, so gluetun picks a new server, and a new exit IP, every time the
container starts. It does not rotate on a timer while running. Today
nothing depends on that address staying put: the `vpn`-tagged indexers
make ordinary proxied requests with no IP-bound cookie, so a new exit
just works. If a solver is ever moved behind the VPN that changes, since
`cf_clearance` is pinned to the solving IP: a restart would invalidate the
cached clearance, the next search would fail with a Cloudflare block, and
the solver would re-solve on the new IP and recover. Self-healing, but
with a window of failed searches. Pinning `SERVER_HOSTNAMES` removes the
whole class of problem and is worth doing first if that move is made.

Diagnosing a failing indexer, in order:

1. **Read the error literally, but distrust the Cloudflare wording.** A
   connection or DNS/SSL failure means the site is unreachable from the
   house IP, so try the `vpn` tag. A Cloudflare block means the challenge
   was not solved, so try a solver tag.
2. **Ask the solver directly** before blaming it. `POST /v1` with
   `{"cmd":"request.get","url":"https://<site>/"}` to `byparr:8191` or
   `flaresolverr:8191` from the `edge` network. `status: ok` with page
   status 200 means the solver is fine and the problem is downstream.
3. **Check for a 429.** Repeated testing rate-limits you, and Prowlarr
   reports that as a generic "Unable to connect to indexer". It resolves
   itself; retesting immediately does not help.
4. **Consider that the site is simply dead.** Some failing public indexers
   no longer resolve or serve content. A failing indexer is not automatically
   a stack problem.

Mirror changes are no longer a special case. The old bypass list named
hostnames, so switching 1337x from `1337x.to` to `1337x.st` failed to
save with a Forbidden that had nothing to do with the mirror. With no
bypass list in play, a mirror switch is just a Base Url edit.

</details>

**LazyLibrarian** is the odd one out twice over. Its proxy lives in
`config.ini` under a `[PROXY]` section rather than in a database:

```ini
[PROXY]
proxy_host = http://<user>:<password>@${COMMON_LAN_IP}:8888
proxy_type = http, https
```

Credentials go inline in the URL because that is the only place it takes
them, and `proxy_type` is the list of schemes to proxy, not the scheme of
the proxy itself. Edit this only while the container is stopped -- it
rewrites `config.ini` on shutdown and will happily discard your changes.

It also has no bypass list of its own, so that comes from `NO_PROXY` in
`docker-stack.yml`. This works because LazyLibrarian makes its requests
through python `requests`, which honours `NO_PROXY` from the environment
even when a proxies dict is passed explicitly. Both `NO_PROXY` and
`no_proxy` are set, since which one is read depends on the library.

**Bazarr** -- Settings -> General -> Proxy. Select HTTP, use the same
host, port and credentials, then exclude `localhost`, `127.0.0.1`,
`sonarr`, `radarr`, `prowlarr` and `bazarr`. Bazarr accepts repeated exact
hostnames here, not CIDR ranges or wildcard patterns.

**Verifying.** From the host, compare the two addresses:

```bash
curl -s https://api.ipify.org; echo          # your house IP
curl -s -x "http://<user>:<pass>@${COMMON_LAN_IP}:8888" https://api.ipify.org; echo
```

The second must differ, and must match the exit IP that
`scripts/vpn-watchdog.sh` last recorded in
`/var/lib/mediastack/vpn-public-ip`.

That proves the proxy works, not that the apps use it. For that, watch
the host connection table while making an app do something outbound:

```bash
# in one shell
watch -n0.5 "ss -tn | grep :8888"
# in another: force a metadata refresh in Sonarr or Radarr
```

Connections to `${COMMON_LAN_IP}:8888` should appear while the refresh
runs. Use Sonarr or Radarr for this, not Prowlarr: Prowlarr no longer
carries an app-level proxy, so its indexer tests deliberately do not
touch port 8888 unless the indexer is tagged `vpn`. Testing a `vpn`-tagged
indexer is the direct check on that path.

### Why some of it cannot be declared

Three different reasons, worth telling apart:

- **The app has no environment variables for it.** Audiobookshelf is the
  clearest case: it reads no OIDC variables at all, so its OIDC settings
  exist only in `absdatabase.sqlite` and can only be entered in the UI. A
  compose block for it would be fiction. The same applies to Immich and
  Cleanuparr.
- **The state is created on first boot.** ntfy builds its user database
  when it first starts, so accounts cannot exist before deployment. That
  is why `init-ntfy.sh` is a separate post-deploy step and not part of
  `init-secrets.sh`.
- **It is somebody else's system.** Cloudflare, Google and the router are
  configured where they live. The repo can record what the settings
  should be, and does, but cannot apply them.

Where a reconcile script is worth writing, the `init-ntfy.sh` pattern is
the one to copy: values from the repo, credentials from `secrets/`,
applied against the app's API after deploy, and a header that says
plainly it is a step you run rather than something compose enforces.

### Bazarr: the part that looks configured but does nothing

Bazarr can be fully connected to Sonarr and Radarr, have providers
enabled, and still never fetch a single subtitle. Three things have to be
true, and only the first is obvious:

1. **A language profile must exist.** Without one there is nothing to
   want. `serie_default_enabled: True` alongside `serie_default_profile: ''`
   is the trap: it reads as configured and means "apply a default profile
   that does not exist".
2. **The default profile only applies to items added AFTER it is set.** An
   existing library keeps `profileId = null` forever. Everything already
   there needs an explicit bulk assign (mass-edit in the UI, or
   `POST /api/series` and `/api/movies` with paired `seriesid`/`radarrid`
   and `profileid`).
3. **Providers need to be enabled**, which is separate from being
   configured.

Two details that cost time here:

- A profile item needs `audio_only_include` as well as `audio_exclude`,
  `hi`, `forced` and `language`. Omit it and assignment fails with
  `KeyError: 'audio_only_include'` from the subtitle indexer, not from
  anything that mentions profiles.
- **Your OpenSubtitles.com API key has nowhere to go, and is not needed.**
  Bazarr hardcodes its own application key in `app/get_providers.py` and
  asks only for the account username and password. The two credentials do
  different jobs: the key identifies the application, the login identifies
  you and your quota. Note it is opensubtitles**.com**, a different account
  system from the old opensubtitles.org.

The captcha solver settings (Anti-Captcha, CaptchaAI, DeathByCaptcha) are
paid third-party services used by exactly four providers: `addic7ed`,
`avistaz_network`, `subs4series` and `zimuku`. Leave them blank unless one
of those is enabled.

`adaptive_searching` backs off on items it repeatedly fails to find, first
retry after three weeks. So the missing count drops fast and then
plateaus; that is the design, not a stall.

### traefik-manager, and where its file has to live

It edits Traefik's dynamic configuration through a web UI, which makes it
the highest-privilege service in the stack: the file it writes defines
routers and middlewares, so anyone who reaches it can remove
`authentik@file` from anything. It is treated like Portainer, the outer
forward-auth gate plus its own login, on an Admins-only Authentik
application, and it runs as PUID/PGID rather than root.

It writes `traefik/dynamic/managed.yml` and never `dynamic.yml`, which is
tracked in git and carries `{{ env "COMMON_DOMAIN" }}` templating that a
YAML round-trip through the UI would destroy, taking out every hostname
rule at once. `CONFIG_PATH` scopes it to its own file; the safety net is
that `dynamic.yml` is tracked, so a stray edit appears in `git status`.

**That file must sit directly in the watched directory, not a
subdirectory.** Three layouts were tested against a live Traefik:

| layout | Traefik reads it | watcher fires on save |
|---|---|---|
| volume mounted at `dynamic/managed/` | yes | **no** |
| plain subdirectory `dynamic/managed/` | yes | **no** |
| file in `dynamic/` itself | yes | yes, ~6s |

Traefik watches only the configured directory and re-reads recursively
when something in it changes, so a file written inside an existing
subdirectory is loaded on the next unrelated change and never on its own.
The UI reports a successful save and nothing happens, which is the worst
of the three outcomes.

Two further traps found while wiring it:

- A nested volume mount inside the read-only `./traefik/dynamic` bind
  **prevents Traefik from starting at all**: Docker cannot create the
  mountpoint under a read-only mount, and the container dies with
  `mkdirat(...): Read-only file system`. Traefik serves every hostname, so
  that is a full outage.
- A file Traefik cannot parse leaves the **previous configuration in
  place**. An empty `http: {}` is rejected with "http cannot be a
  standalone element", so deletions appear not to work while the error sits
  in the log. Remove the file rather than emptying it.

The image tag carries no `v` prefix even though the GitHub releases do;
`v1.13.5` is a 404 on ghcr and Swarm reports only "manifest unknown".

### Prowlarr definitions that need a local override

`Definitions/` is rewritten by Prowlarr on every update, so edits there do
not survive. `Definitions/Custom/` does, but it is for ADDING indexers,
not overriding: a custom file whose `id` or `name` matches a built-in is
rejected with "does not have unique file name or Indexer name".

EBookBay is the worked example. Its built-in definition points at
`https://ebb.la/`, which serves a valid Sectigo certificate issued for
`audiobookbay.lu`, so every connection fails certificate verification.
Prowlarr reports that as "DNS/SSL issues... try a VPN/proxy", which sends
you chasing the wrong thing entirely: DNS resolves fine and the TLS
handshake completes.

The site itself is up and its selectors still match. The fix is a custom
definition with a unique id using the `http://` link the definition
already ships as `legacylinks`, sidestepping TLS rather than disabling
certificate validation globally in Prowlarr and weakening every other
indexer to fix one. Note the domains that LOOK right are not: `ebookbay.to`
has a valid matching certificate and is a parked domain serving a JS
redirect, and `theebooksbay.com` is a JS challenge. Fetch the page body
before trusting a 200 plus a good certificate.

### Cleanuparr rules

Out of the box Cleanuparr ran its jobs on schedule and did nothing: no
stall or slow rules, metadata and failed-import strikes at 0 (off), and
no seeding rules. What it does now, all set in its UI (or its API with
the per-user key) and stored in `.appdata/cleanuparr/cleanuparr.db`:

| Job | Rule | Effect |
|---|---|---|
| Queue cleaner (every 5 min) | Magnet still fetching metadata after 12 checks (1 h) | Removed from the *arr, blocklisted, re-searched |
| | Stalled for 36 checks (3 h), strikes reset after 10 MB of progress | same |
| | Under 100 KB/s for 72 checks (6 h) | same |
| Download cleaner (every 30 min) | `Movies`, `TV`, `Music`, `Books`, `comics`: ratio 4, or 60 days (1440 h) seeding, whichever comes first | Torrent and its files deleted |

Private-tracker torrents hit by a queue rule are dropped from the *arr
but left in qBittorrent. Uncategorized torrents are never touched by the
seeding rule, since nothing imported them.

Deleting the files is safe because nothing in those categories is the
only copy. Radarr, Sonarr and Lidarr import by hardlink (checked:
`copyUsingHardlinks` is on in all three), so deleting the download side
leaves the library copy. Mylar3 (`file_opts = move`) and LazyLibrarian
(`DESTINATION_COPY` off, its default) move files out on import, so their
torrents have nothing left on disk by then anyway.

Three Cleanuparr traps, all confirmed in its source
(`SeedingRuleEvaluator.cs`, `DownloadService.cs`):

- Seeding rules are picked by filter, not by outcome. The first rule, in
  priority order, whose categories, trackers, tags and privacy match a
  torrent is the only rule evaluated for it. Two rules on the same
  categories do not combine; the second never runs.
- "Max Inactive Days" cannot trigger a removal. It is ANDed in front of
  the ratio / seed-time check, so "idle 14 days OR ratio 4 OR 60 days"
  cannot be expressed. Adding it to this rule would also mean a torrent
  that keeps uploading is never removed, which is why it is off (-1).
- `/api/configuration/queue_cleaner` always returns empty `stallRules`
  and `slowRules`; the rules live at `/api/queue-rules/stall` and
  `/api/queue-rules/slow`.

### The comics chain

Four hops, and each one is configured somewhere different:

1. **Prowlarr -> Mylar3.** Mylar3 is registered in Prowlarr as an
   application (implementation `Mylar`, `fullSync`, categories
   `[7000, 7030]` Books and Books/Comics). Prowlarr pushes its indexers in;
   do not add indexers inside Mylar3 by hand or the next sync will fight
   you. 7000 matters: trackers file most comics and manga under Books (or
   Other), almost never under Comics, so with 7030 alone every search
   returned nothing and Nyaa.si never reached Mylar at all.

   Even with the right categories, Mylar3 searches one issue at a time
   (`Series 001`). Torrent releases of manga arrive as whole-volume packs
   (`Title v01-21`) and many western ones as ranges (`Saga (001 - 023)`),
   which that matching does not accept, so expect Mylar3 to find little on
   torrent indexers. Manga is picked by hand in Prowlarr instead (see
   "Manga: picked by hand in Prowlarr" below).
2. **Mylar3 -> qBittorrent.** `torrent_downloader = 5` (qbittorrent) with
   `qbittorrent_host = http://qbittorrent:8080`. There is no
   `qbittorrent_port` setting -- the host field is a full URL, because
   Mylar3 hands it straight to qbittorrent-api. Username and password are
   empty on purpose: qBittorrent has `WebUI\AuthSubnetWhitelist` set to
   `COMMON_EDGE_SUBNET`
   enabled and every app on `edge` falls inside it, which is the same
   reason Sonarr's client has no credentials either.
3. **Mylar3 -> disk.** `destination_dir = /comics`, which is
   `${COMMON_MEDIA}/Comics`. qBittorrent, Mylar3 and Sonarr all see the
   download tree at the same `/downloads` path, so no remote path mapping
   is needed.
4. **Komga -> readers.** Komga mounts the same tree at `/data`, and needs
   a library pointing at it. Without that library Komga shows nothing no
   matter how much Mylar3 files, and nothing warns you: an empty Komga
   looks identical to a Komga that has not been given a library.

   That mount is **read-write**, not read-only, even though Mylar3 also
   writes there. Komga's file operations genuinely need it: deleting a
   book or series from disk, and the duplicate-page tooling
   (`/api/v1/page-hashes/{hash}/delete-all|delete-match`) which strips
   repeated ad pages by rewriting the archive. None of that happens
   automatically, so the two do not race; read-only simply removed the
   repair tooling without preventing anything.

Mylar3's API has to be on for Prowlarr and Organizarr to talk to it
(`api_enabled = True`). It ships off, with `api_key = None` as a literal
string rather than an empty value, which is its own trap: read back
naively that looks like a key.

### Comics through Mylar3: the finish line

Komga reads `Comics/`, so a grab only shows up there once Mylar3 has filed
it. With qBittorrent, Mylar3 has no way to be told a torrent finished
(auto-snatch is rTorrent and Deluge only), so its **folder monitor** is the
only thing that notices: it scans `check_folder` every
`download_scan_interval` minutes, matches files to Snatched issues and moves
them into `/comics`. Three things must agree, and any one missing leaves
issues stuck at Snatched with the file sitting in Downloads:

- qBittorrent's `comics` category saves to `/downloads/comics`, and
  qBittorrent's default torrent management mode is **Automatic**
  (`auto_tmm_enabled`). A category's save path only applies to torrents in
  automatic mode, and Prowlarr and Mylar3 both add torrents in manual mode,
  so with the default left on Manual every torrent lands in `/downloads`
  no matter what its category says. Check this first if a download is in
  the wrong place.
- Mylar3 has `enable_check_folder = True`, `check_folder` and
  `qbittorrent_folder` both `/downloads/comics`.
- The **Folder Monitor** job is not paused. Mylar3 keeps that state in its
  database (`jobhistory`), and a paused job wins over the config file, so
  `enable_check_folder = True` alone does nothing. Resume it under Manage ->
  Job Manager, or with
  `curl "http://mylar3:8090/jobmanage?job=Folder%20Monitor&mode=resume"`
  from a container on `edge`.

Series added from foreign editions (Carlsen, Norma, Pika, JBC) will not
match English releases; track the English edition.

### Manga: picked by hand in Prowlarr

Mylar3 follows ComicVine's western catalog, so manga sat "Wanted" with
nothing ever grabbed. Manga goes the other way round: nothing is automatic,
and you choose each release.

1. In Prowlarr, search by hand (Nyaa.si, Tokyo Toshokan and ACG.RIP are
   the indexers that carry it) and pick the release.
2. In the grab dialog, choose the download client **qBittorrent (manga)**.
   It is a second client at priority 25, pointing at the same qBittorrent
   with category `manga`; the default `qBittorrent` client (category
   `prowlarr`) keeps priority 1 for everything else.
3. qBittorrent's `manga` category saves to `/comics/Manga`, which is
   `${COMMON_MEDIA}/Comics/Manga`, and the torrent keeps seeding from
   there. Komga already has a library on `Comics/`, so it appears on the
   next scan with no extra setup.

Torrent folder names become Komga series names, so expect `[Group] Title
v01-v10` style titles; rename in Komga's metadata, not on disk, or the
torrent stops seeding. The `comics` and `manga` categories are runtime state
in qBittorrent's config and the second client is runtime state in Prowlarr's
database, so a rebuilt `.appdata` needs them recreated by hand.

## Authentik first boot

Can't be scripted via env vars -- Authentik configures this through its
own UI after first start:

1. Visit `https://auth.yourdomain.com/if/flow/initial-setup/`, create
   the admin account.
2. **Applications -> Providers -> Create**: type *Proxy Provider*, mode
   *Forward auth (single application)*, external host
   `https://auth.yourdomain.com`.
3. **Applications -> Outposts**: use the embedded outpost, assign the
   provider you just made to it.
4. `traefik/dynamic/dynamic.yml`'s `authentik` middleware already points
   at `http://authentik-server:9000/outpost.goauthentik.io/auth/traefik`
   -- matches the embedded outpost's default path, nothing to change
   there.
5. Every service in `docker-stack.yml` already carries
   `traefik.http.routers.<name>.middlewares=authentik@file` -- once the
   outpost is live, hitting any of those URLs redirects to an Authentik
   login first.

That covers the default forward-auth gate every app gets automatically.
For the two other patterns from "Authentik integration patterns" above:

- **Header-trust (Grafana/Navidrome-style):** nothing extra to set up
  in Authentik -- the identity header rides along with the forward-auth
  check you just configured. On the app side, point it at
  `X-authentik-username` (Grafana's `GF_AUTH_PROXY_*` env vars,
  Navidrome's `ND_EXTAUTH_*`) and make sure it's on `internal`, not
  `edge`, so nothing else can forge that header. Any router for it
  that skips `authentik@file` must carry `strip-authentik-identity@file`.
- **Real OIDC (Portainer-style):** create a *second*, separate OAuth2/
  OpenID Provider + Application in Authentik (don't reuse the proxy
  provider above -- different provider types, one app per provider).
  Point the target app's OAuth settings at Authentik's standard
  `/application/o/{authorize,token,userinfo}/` endpoints. If the app
  needs real role/permission mapping (not just login), add a custom
  `groups` scope mapping in Authentik and wire the app's own
  "auto-assign admin to this group" setting to it -- a plain OAuth login
  by itself only proves identity, not authorization.

  Two things cost hours on the Immich and Audiobookshelf providers. Check
  both on any new one.

  **Set `grant_types` explicitly.** Creating a provider through `ak shell`
  with `OAuth2Provider.objects.get_or_create(...)` leaves that field
  EMPTY rather than applying the model default. Authentik then rejects
  every authorization-code request with `invalid_request` / "The request
  is otherwise malformed", and the app reports something vague like
  "Failed to finish oauth". The giveaway is only in Authentik's log:

  ```
  event: "Invalid grant_type for provider"
  grant_type: "authorization_code"
  ```

  `['authorization_code', 'refresh_token']` covers a browser app with a
  mobile client. A provider created through the web UI instead gets every
  grant type including `password` and `client_credentials`, which these
  apps have no use for.

  **Set the app's "match existing user by" rule before the first login.**
  Unset, the first OIDC login creates a NEW local account rather than
  linking to the existing admin. Two accounts then share a username,
  which breaks *local* login as well, because the lookup finds the OIDC
  account and that one has no password. Recovery means moving the stored
  subject claim onto the original account and deleting the duplicate.
  Matching on email avoids it entirely, and needs the email actually
  populated on both sides -- Authentik had it, Audiobookshelf did not.

  Diagnose either from Authentik, not the app. The app only ever sees a
  generic failure; Authentik logs the precise reason:

  ```
  docker logs <authentik-server> 2>&1 | grep -iE "invalid_client|grant_type|malformed"
  ```

Plex is deliberately excluded from any of this (see
`traefik/dynamic/dynamic.yml` comment) -- its own mobile/TV apps can't
complete a browser SSO redirect. It relies on your Plex account
instead, same reasoning as Navidrome's `/rest/*` Subsonic path.

## Directory layout expected under your media root

Matches what's already there -- no new folders created. Set
`COMMON_MEDIA` in `.env` to wherever this lives on your host:

```
Movies/          -> Radarr, Plex, Bazarr
TV/              -> Sonarr, Plex, Bazarr
Music/           -> Lidarr, Plex, Navidrome
EBooks/          -> LazyLibrarian, Plex
Comics/          -> Mylar3 (writes), Komga (reads, mounted read-only)
Manga/           -> Suwayomi (writes); Komga does not read this tree
Pictures/        -> Immich, as a read-only External Library
(anything else)  -> Plex only, via its full data mount
```

`COMMON_DOWNLOADS` and `COMMON_COMPLETED` (also set in `.env`) are
qBittorrent's active/completed folders, also mounted into Sonarr/
Radarr/Lidarr/LazyLibrarian so they can import finished downloads.
`COMMON_UPLOADS` is Copyparty's dedicated `uploads` share. ClamAV scans
that share and `COMMON_COMPLETED`; admin writes elsewhere in the broader
file manager are intentionally outside automatic scanning.

### Malware scanning

ClamAV complements Suricata: Suricata inspects network traffic, while
ClamAV checks files after they land. `antivirus-exporter` waits two
minutes for a file to settle, streams files up to 4000 MiB to `clamd`, and
rescans unchanged files every 30 days. Work is bounded to 25 files or
50 seconds per cycle so a large initial backlog cannot make health metrics disappear.
Known audio/video formats and `.bin` firmware dumps over
that limit are ignored rather than consuming hours of I/O for little
benefit; Prometheus warns about oversized archives, documents, and other
unexpected file types so they do not disappear silently.

Grafana provisions **Antivirus (ClamAV)** under the `mediastack` folder.
It shows live engine/signature health, inventory progress, detections,
errors, oversized files, throughput, and the operator commands below.

Scanning is deliberately alert-only. A detection remains in place and
keeps `AntivirusThreatDetected` firing until an operator reviews and
removes it. The affected path and signature are in:

```bash
docker service logs mediastack_antivirus-exporter --since 1h
```

The scanner has read-only mounts and cannot delete or quarantine data.
Use Copyparty's top-level `uploads` share for files that need automatic
coverage. Scanner state lives under `${COMMON_CONFIG}/antivirus`; virus
definitions live in the regenerable `clamav_db` volume.

Force every eligible file back through ClamAV, or inspect progress:

```bash
scripts/antivirus-scan.sh full
scripts/antivirus-scan.sh status
```

The force command clears scan freshness, restarts only the scanner, and
then works through the queue in bounded batches. ClamAV and other media
services remain online.

**Keep all three on one filesystem.** The *arr apps import by hardlinking
out of the download folder into the library, which only works within a
single filesystem. Put the library on one mount and the downloads on
another and every import silently becomes a full byte-for-byte copy that
runs at disk speed, doubles the space used until the torrent is removed,
and gives no error to tell you it happened. Here that filesystem is a
single btrfs volume spanning three disks (`-d single -m raid1`), mounted
at `/mnt/Media`, holding `Movies/`, `TV/`, ... alongside `Downloads/` and
`Completed/`.

### Things that are not libraries

Two dot-prefixed directories sit at the array root:

```
.appdata/immich/   -> Immich's managed store (COMMON_APPDATA)
.backups/local/    -> config-volume snapshots (COMMON_BACKUP_LOCAL)
```

They are dot-prefixed on purpose. Immich's store in particular is
bookkeeping, not a library: it is `library/ upload/ thumbs/
encoded-video/ profile/ backups/`, six internal folders that Immich owns
and that mean nothing to anything else. Left at the library root it shows
up in every `ls`, in Plex's folder picker, and in anything that walks the
tree looking for media. It still has to be on the array rather than in a
Docker named volume, because every photo the household uploads lands in
it and the OS SSD has no room to grow into.

The photos that already existed are a separate thing: they stay in
`Pictures/` and Immich indexes them in place, read-only, as an External
Library (`/external/pictures` inside the container). Nothing is moved
into Immich's store, and a delete in the Immich UI cannot reach them.

## Usage

Everyday operation, run from the repo folder on the manager. This section is the short path. The sections after it explain each part in depth, and `scripts/README.md` documents every script.

### Check that everything is healthy

```
./scripts/status.sh
```

One read-only pass over nodes, services, containers, timers, backups and open alerts. It exits 0 when all is well and 1 when something needs a look. The Grafana dashboards and phone alerts cover the same ground continuously.

### Change something and deploy it

Edit the compose file or config, then deploy through the wrapper, never `docker stack deploy` by hand. The wrapper loads `.env` first, which `docker stack deploy` does not do.

```
./scripts/deploy.sh stack       # the core Swarm stack
./scripts/deploy.sh dns         # Pi-hole
./scripts/deploy.sh ai          # Ollama and Open WebUI
./scripts/deploy.sh configured  # everything listed in COMMON_DEPLOYMENT_COMPONENTS, in order
```

The other targets (`download`, `plex`, `tdarr`, `audiomuse`, `ids`, `i2p`, `home`, `comfyui`, `recovery`) are listed at the top of `scripts/deploy.sh`.

- A stack deploy restarts only the services whose definition changed. A changed file that is bind-mounted into a service does not count as a change, so restart that service by hand: `docker service update --force mediastack_<name>`.
- After any Traefik restart, force-restart cloudflared so the tunnel reconnects: `docker service update --force mediastack_cloudflared`.
- Your own additions go in the git-ignored `docker-stack.local.yml` and `traefik/dynamic/local.yml` (see "Local-only additions").

### Look at a service

```
docker service ls                               # every service and its replica count
docker service ps mediastack_<name>             # where it runs and why it restarted
docker service logs -f mediastack_<name>        # follow its log
```

Standalone containers (Pi-hole, Plex, the download stack) use plain `docker logs -f <name>`. Logs from everything are also searchable in Grafana under Explore, with the Loki datasource.

### Update

Diun reports newer images, and the weekly night shift applies them with a check and rollback (see "Updates"). To run it yourself:

```
./scripts/night-shift.sh -WhatIf    # show what would update, change nothing
./scripts/night-shift.sh            # what the weekly timer runs
```

Traefik, Authentik, the databases and Pi-hole are never updated automatically. Read their release notes and update them by hand.

### Back up and restore

Backups run on timers (daily local, daily off-site, weekly verification). To bring something back:

```
./scripts/restore.sh list                  # local backups
./scripts/restore.sh app <name>            # show the plan for one app
./scripts/restore.sh app <name> --apply    # restore it in place
./scripts/restore.sh db <name> --apply     # load a database dump
```

Nothing changes without `--apply`, which also asks you to type the name.

### Secrets and sanity checks

```
./scripts/init-secrets.sh --check    # which secrets exist, changes nothing
./scripts/swarm-preflight.sh         # safe to deploy on a multi-node cluster?
./scripts/check-swarm-zombies.sh     # run after any --force update
./scripts/check-repository-privacy.sh   # before a commit: nothing private in tracked files
```

### Where to go next

| You want to | Read |
|---|---|
| Understand how the pieces fit | "Architecture" and "Why the stack is split across compose files" |
| Know who can reach which app | "Who can reach what: the access tiers" |
| Add a new app | "Local-only additions" and the existing services in `docker-stack.yml` |
| Fix something that broke | "Monitoring & logs" and "Alerting" |
| Run a specific script | `scripts/README.md` |

## Local AI (Ollama + Open WebUI)

`docker-compose.ai.yml`, deployed with `./scripts/deploy.sh ai`. Reachable
at `ai.<domain>`, gated to the Admin and Contributor tiers.

### Why it is not in the Swarm stack

`docker stack deploy` ignores GPU reservations. It does not warn, it does
not fail: the service comes up, works, and runs every model on the CPU at
a fraction of the speed, with nothing anywhere reporting that the card is
idle. Same reason Plex is a standalone compose.

### The GPU wiring, and the trap in it

`driver: nvidia` with `capabilities: [gpu]`, exactly what Plex uses. No
`daemon.json` change and no Docker restart is needed, because
`nvidia-container-toolkit`'s prestart hook injects the driver libraries
and `nvidia-smi` into the container at start.

That injection only works on glibc images. Point the identical block at an
Alpine image and the `/dev/nvidia*` nodes appear, `nvidia-smi` does not,
and CUDA never initialises. The device nodes showing up makes it look like
the GPU passed through when nothing usable did. Ollama and Open WebUI are
both Debian-based, so this is fine here, but do not assume it survives a
switch to an Alpine variant.

Docker 25+ also supports CDI directly (`--device nvidia.com/gpu=all`
against the spec in `/etc/cdi/nvidia.yaml`), which does work on Alpine
because it bind-mounts rather than running `ldconfig`. Compose does not
drive that path the same way, which is why this uses the older reservation
syntax.

### GPU sizing

Model weights, KV cache, desktop use, and concurrent transcodes all consume
VRAM. Tune these `.env` values for the installed card:

| Setting | Default | Why it is changed |
| --- | --- | --- |
| `OLLAMA_MAX_LOADED_MODELS` | `1` | Each resident model consumes VRAM. |
| `OLLAMA_NUM_PARALLEL` | `1` | Each parallel slot gets its own KV cache. |
| `OLLAMA_KEEP_ALIVE` | `5m` | Releases idle model memory for other GPU workloads. |
| `OLLAMA_KV_CACHE_TYPE` | `q8_0` | Reduces long-context KV-cache memory with modest quality impact. |

Models live on the array (`COMMON_APPDATA/ollama`), not in a named volume.
They are large and can be restored by pulling them again.

### Ollama has no authentication

None. Not "weak", none: anything that can reach port 11434 can load
models, run inference and delete them. So it is not on the `edge` overlay
and has no Traefik router. It sits on a private bridge that only Open
WebUI joins. If you ever give it a route, understand you are publishing an
unauthenticated API.

### OIDC

Open WebUI does real OIDC against Authentik, so there is no
`authentik@file` middleware in front of it, same as Immich and
Audiobookshelf. Unlike those two it reads its credentials from environment
variables rather than its own settings UI, so they live in `.env`.

Roles come from the `groups` claim, the same pattern Portainer uses.
`OAUTH_ALLOWED_ROLES=Admin,Contributor,Family` decides who may sign in and
`OAUTH_ADMIN_ROLES=Admin` decides who administers it. `Family` is included
deliberately so authenticated household users can use it. When Ollama
shares a GPU with Plex, conservative model and parallelism limits keep
concurrent work within available VRAM.

### Household visibility

Part of why this exists is to teach kids to use AI well, which means an
admin has to be able to read back what was actually asked. Three settings
decide whether that is possible, and two of them default against it:

| Setting | Default | Set to | Effect |
| --- | --- | --- | --- |
| `ENABLE_ADMIN_CHAT_ACCESS` | true | true | Admins can read any user's chats. Stated explicitly so an upstream default change shows up here rather than silently removing the capability. |
| `USER_PERMISSIONS_CHAT_TEMPORARY` | true | **false** | Left on, any user flips "Temporary Chat" in the UI and that conversation is never written to the database. |
| `USER_PERMISSIONS_CHAT_DELETE` | true | **false** | A saved chat that can be deleted is a record only until someone decides otherwise. |

Temporary Chat is the one that matters. It is a single toggle in the chat
UI, it is on by default, and a conversation held that way is not hidden or
private, it is absent. No amount of admin access recovers it afterwards,
because nothing was ever stored.

`USER_PERMISSIONS_CHAT_DELETE_MESSAGE` is left at its default of true, so
individual messages can still be removed from a conversation. Turn it off
too if whole-conversation integrity matters more than letting someone
clean up a bad prompt.

Open WebUI shows users no indication that an administrator can read their
conversations, so `WEBUI_BANNERS` adds one. It is set `dismissible: false`
deliberately: a notice you click away once and never see again is not a
notice.

That banner is not a legal formality, it is the actual lesson. These tools
are monitored in nearly every school and workplace tenant, usually without
saying so anywhere in the interface. An instance that quietly behaved
better than that would teach exactly the wrong instinct. Knowing to assume
someone can read it is the transferable skill; this is just the one place
where the assumption is stated out loud.

The provider needs `grant_types` set explicitly. Creating one through the
ORM leaves that field empty because no model default is applied, and the
resulting failure is an opaque client error with nothing useful in the
logs. This cost hours on Immich and Audiobookshelf; see the OIDC pitfalls
section above.

### A new hostname needs its own DNS record

The tunnel ingress is already a wildcard (`*.<domain>` to Traefik), so
adding a service needs no cloudflared config change. It does need a CNAME,
which the wildcard does not provide:

```bash
cloudflared tunnel route dns mediastack ai.yourdomain.com
```

Without it the name simply does not resolve, which looks like the service
being down rather than like a missing record.

## Local-only additions

Anything personal to one install (custom error pages, themed assets, extra
routes) lives in two untracked files, so the tracked ones stay generic and a
`git checkout` can never break a running stack:

- `docker-stack.local.yml` adds services. `scripts/deploy.sh stack` includes
  it in `docker stack deploy` when it exists.
- `traefik/dynamic/local.yml` adds Traefik routers, middlewares and
  services, picked up live. It must define `edge-hook`, the middleware the
  websecure entrypoint runs first; `traefik/local.yml.example` is the no-op
  version, and deploy installs it if the file is missing.
- `NTFY_ICON` in `.env` (optional) is a PNG URL shown on notifications.

## ComfyUI (image generation)

`docker-compose.comfyui.yml`, deployed with `./scripts/deploy.sh comfyui`
(builds `comfyui/Dockerfile`, which pins a ComfyUI release and installs the
CUDA 12.6 build of PyTorch). Same GPU-reservation reasoning as Ollama, so it
is a standalone compose, and the same Debian-image rule applies.

**On demand, started by a visit.** It is left out of
`COMMON_DEPLOYMENT_COMPONENTS` and has `restart: "no"`. A loaded model holds
VRAM that Plex, Ollama and the desktop share, so it only runs while wanted.
`./scripts/deploy.sh comfyui` builds it and leaves it stopped, and starts
`comfy-gate`, which sits behind `comfyui.<domain>`. An admin opening that
page starts the container (about 20 seconds, with a waiting page), traffic
including websockets then passes straight through, and the gate stops it
again after `COMFYUI_IDLE_MINUTES` (default 30) with nothing running, queued
or being changed. `docker stop comfyui` stops it sooner; `docker compose
-f docker-compose.comfyui.yml down` removes the gate as well, so deploy
again after. `COMFYUI_ARGS` in `.env` (default `--lowvram`) is passed
straight to ComfyUI; on an 8 GB card that is what lets an SDXL checkpoint
run alongside a desktop session.

**Why it is safe to expose.** ComfyUI has no login and its custom-node
manager runs arbitrary Python, so it shares a network with nothing but the
gate. The gate accepts requests only from Traefik, and only ones carrying
Authentik's `Admin` group; a cross-site POST or websocket (wrong `Origin`) is
refused. Its Docker access is a socket proxy that allows `start` and `stop`
and nothing else, on a network ComfyUI cannot reach. Setting it up for a new
install: `scripts/authentik-proxy-app.sh comfyui comfyui.<domain> Admin`, a
CNAME (`cloudflared tunnel route dns mediastack comfyui.<domain>`) and
`scripts/sync-local-dns.py --apply`. Direct access from the host or an ssh
tunnel stays at `127.0.0.1:8188`.

**Loopback only, no Traefik route.** ComfyUI has no authentication and its
custom-node manager installs and runs arbitrary Python, so anything that can
reach port 8188 can run code on the host. It is published on
`127.0.0.1:8188` only. From another machine use an SSH tunnel:
`ssh -L 8188:127.0.0.1:8188 <host>`.

Everything it keeps is under `COMMON_APPDATA/comfyui`: `models/checkpoints`
(drop `.safetensors` files here), `input/`, `output/` and `user/`, plus an
empty `custom_nodes/` that ComfyUI refuses to start without. Leave it empty:
custom nodes are third-party code. Weights
can be downloaded again, so only `output/` and `user/` are worth backing up.

## Hermes Agent (sandboxed)

[Hermes Agent](https://github.com/NousResearch/hermes-agent) writes files,
runs commands and builds its own skills. It runs here on trial terms
(`docker-compose.hermes.yml`, `scripts/deploy.sh hermes`): the only
network it joins is the private `ai` bridge, so it reaches Ollama by name
and the internet through NAT and nothing else in the stack; its only mount
is its own data directory, which is also the only place the image lets it
write (`HERMES_WRITE_SAFE_ROOT=/opt/data`). No Docker socket, no host
paths, no media. Widening any of that is a deliberate act, not a default.

**The model is the local Ollama.** `config.yaml` sets provider `custom`
and `base_url: http://ollama:11434/v1`. Two things have to be true or it
will not answer:

- **A 64k context.** Hermes refuses anything smaller for tool use and
  Ollama's default is 2048, so `qwen3.5-64k` exists: a two-line Modelfile
  over `qwen3.5:4b`, with `num_ctx 65536`. It reports tool support, and at
  64k it fits mostly on an 8 GB card where the old 8B model did not.
- **Thinking off.** `agent.reasoning_effort: "none"` keeps replies short and
  quick; the model can think, but Hermes does not ask it to.

Expect it to be slow whenever Tdarr or AudioMuse hold the card: the
64k cache does not fit beside them, so layers spill to the CPU. With
`MAX_LOADED_MODELS=1`, Hermes and anyone chatting in Open WebUI also
evict each other's model.

**Two ways in.** `docker exec -it hermes hermes` for the terminal UI, or
the web dashboard on `127.0.0.1:9119` (tunnel with `ssh -L 9119:127.0.0.1:9119`
from anywhere else). The dashboard has its own gate: inside a container it
must bind `0.0.0.0`, and it refuses to do that with no auth provider
registered, which is the correct instinct. Give it one, in
`.appdata/hermes/config.yaml`:

```yaml
dashboard:
  basic_auth:
    username: "you"
    password_hash: "scrypt$..."   # never the plaintext
```

Compute the hash where the password never lands on disk:

```bash
docker exec -it hermes python -c \
  "from plugins.dashboard_auth.basic import hash_password; print(hash_password('your-password'))"
```

That file is git-ignored with the rest of `.appdata` and rides the normal
config backup.

**Third way in: ntfy, on its own topic.** The gateway (`command: ["gateway",
"run"]`) subscribes to the topic `hermes` and answers there, so agent chatter
never lands in `alerts`. Its ntfy user, token and topic grants are created the
same way `scripts/init-ntfy.sh` makes the alert ones; the token lives in
`secrets/hermes.env`. Subscribe the phone to that topic with the existing
account, which has read and write on it.

It reaches ntfy over the `chat` overlay, which carries ntfy and Hermes and
nothing else. Two dead ends made that necessary: the public ntfy hostname is
behind Cloudflare Access and a container cannot log in to it, and `edge` would
have handed a sandboxed agent the whole stack. ntfy has no user identity, so
the topic itself is the trust boundary: private, token-protected, and pinned
with `NTFY_ALLOWED_USERS`.

**Fourth way in: the Android client, over two hostnames.**
[hermes-android](https://github.com/rusty4444/hermes-android) (community
Flutter app, MIT) talks to Hermes's API server on 8642 with a bearer
`API_SERVER_KEY` and nothing else, so it cannot complete an Authentik
browser redirect. That forces a split, and it has to be two hostnames, not
one path split: the dashboard and the API server both serve `/api/sessions`,
so no path rule can tell them apart.

| Hostname | Backend | Gate |
|---|---|---|
| `hermes.<domain>` | dashboard, 9119 | `authentik@file`, Admin-only application, plus the dashboard's own basic-auth login |
| `hermes-api.<domain>` | API server, 8642 | none at Traefik; bearer `API_SERVER_KEY` only (plus the stack-wide rate limit and CrowdSec bouncer) |

The hermes-api router only matches `/v1` (minus `/v1/browser-control`),
`/api/sessions` and `/health`; `/api/jobs`, `/api/cron`, `/api/model`,
`/api/platforms` and `/health/detailed` 404 at Traefik even with the key, so
a leaked key cannot schedule jobs or reconfigure the agent. If the app
complains about a missing feature, that allowlist is the first place to look.

Hermes runs commands, so that key is a shell credential. The API server
refuses to start with a weak one, and unauthenticated requests get a 401 from
Hermes itself, but there is no second lock on that hostname by design.
Both ports are published on the `docker_gwbridge` gateway address
(`docker-compose.hermes.yml`) and reached by static routes in
`traefik/dynamic/dynamic.yml`, the Pi-hole and Home Assistant pattern, so
Hermes never joins `edge` and the sandbox is unchanged. 8642 is not published
on the LAN address at all.

The key lives in `.appdata/hermes/.env`, which Hermes generates itself and
which wins over the container environment (setting `API_SERVER_KEY` in
`secrets/hermes.env` as well just logs a conflict warning at boot; only
`API_SERVER_ENABLED`, `API_SERVER_HOST=0.0.0.0` and `API_SERVER_PORT` belong
there). In the app, set Host to `https://hermes-api.<domain>` and paste the
key. The app's dashboard features (memory, cron, skills) will not work over
the public hostname, since they would have to pass Authentik. Create
explicit Cloudflare tunnel DNS routes for both hostnames, and the `hermes`
Authentik application/provider bound to `Admin` (proxy provider, forward
single, on the embedded outpost).

**One agent per profile, not one bot for everyone.** A single gateway means
one memory and one set of skills shared by whoever holds the key. Separate
users need separate profiles (`hermes profile create alice`), each with its
own config, memory, skills, `API_SERVER_KEY` and port, and a gateway per
profile; each advertises its profile name as its model ID, which is how a
frontend such as Open WebUI can treat them as isolated backends. None of that
is set up here. Note `MAX_LOADED_MODELS=1` on a card shared with Tdarr and
AudioMuse: concurrent users evict each other's model.

**A shared Obsidian vault.** Syncthing (`syncthing` in
`docker-compose.ai.yml`) keeps `${COMMON_CONFIG}/obsidian/vault` in step with
the phone as plain files, so Hermes reads the same notes. LiveSync was
rejected for that reason: it keeps notes in CouchDB, which the agent could
not read without a bridge. The vault is under `.appdata`, so the normal
config backup covers it.

Hermes gets the vault at `/opt/data/vault`, **read-only, with one writable
subfolder, `Hermes/`** (`docker-compose.hermes.yml`). It can search and read
every note and add its own under `Hermes/`, which syncs to the phone, but it
cannot edit or delete yours, and a bad agent run cannot rewrite notes that
Syncthing would then carry to every device. The nested mount only works if
`obsidian/vault/Hermes` already exists on the host; `bootstrap.sh` creates
it. To use it, tell the agent to read `/opt/data/vault` and write only under
`/opt/data/vault/Hermes`.

Sync needs no public hostname: devices find each other through Syncthing's
global discovery and relays, authenticated by device ID and TLS. 22000 is
published on the LAN address only for direct connections at home, and
nothing is forwarded on the router. The only web surface is the admin GUI at
`syncthing.<domain>`: an Admin-only Authentik application, plus a GUI
password of its own because `edge` is shared and any container there could
otherwise reach 8384. Usage reporting is off. `insecure-skip-host-check` is
on, which Syncthing needs behind a reverse proxy and which is acceptable
only because the Authentik gate and password sit in front.

Pairing, once: install Syncthing-Fork on the phone (the official Android
app was discontinued), add this server's device ID there, then accept the
phone in the GUI and share the `obsidian` folder. Point Obsidian's vault at
the synced folder. Add the same ignore lines as the server's `.stignore`
(`.obsidian/workspace.json`, `.obsidian/workspace-mobile.json`,
`.obsidian/cache`, `.trash`) on the phone: `.stignore` itself is never
synced, and per-device workspace state conflicts constantly otherwise.
Create a Cloudflare tunnel DNS route for `syncthing.<domain>` and the
`syncthing` Authentik application/provider bound to `Admin`. The image is
pinned to `syncthing/syncthing:2` and excluded from `roll-unpinned.sh`.

**Side tasks run locally too.** Session titles, context compression and the
post-turn review default to Gemini Flash through OpenRouter or Nous Portal,
neither of which has an account here; `auxiliary.*.provider: "main"` points
them at the same Ollama, with concurrency 1 because a burst of side calls
would evict the model mid-answer. Startup still logs provider warnings for
the tools that genuinely need a hosted vision or search provider: those tools
stay unavailable, which is correct, and the log is capped.

## Router metrics (AiMesh)

The router syslog already shipped to Loki carries **events**, not numbers:
boots, WAN transitions, DDNS updates, dropbear logins. There is nothing in
that stream to chart, which is why "how warm is the radio" and "how much is
crossing the backhaul" needed a separate collector.

`scripts/router-exporter.py` SSHes to each device every two minutes and
reads `/proc` and `wl`. No SNMP (not enabled, and turning it on means an
Entware package plus another LAN listener), no agent on the router (`/opt`
and `/jffs` do not survive a firmware update). Dashboard: **Routers
(AiMesh)**, uid `routers`.

### The mesh nodes were never covered

An AiMesh node forwards its logs nowhere. The two nodes are separate
devices that happen to be centrally configured, which is why the Loki
`router` job only ever had one host in it, `c2rtr`. Node addresses are
discovered from the main router's own `cfg_device_list` on each run rather
than hardcoded, so a node that gets a new DHCP lease is still found.

### What it collects

| Metric | From | Notes |
|---|---|---|
| load, cores | `/proc/loadavg`, `/proc/cpuinfo` | charted as load per core, so 1.0 means saturated on any model |
| memory | `/proc/meminfo` | 512 MB and **no swap**: exhaustion drops connections rather than slowing down |
| SoC temperature | `/sys/class/thermal/thermal_zone0` | |
| per-radio temperature | `wl -i ethN phy_tempsense` | eth5 is 2.4 GHz, eth6 is 5 GHz |
| throughput | `/proc/net/dev` | counters, charted as a rate |
| wifi clients | `wl -i ethN assoclist` | counted where they are actually associated |
| uplink RSSI, noise, SNR, rate | `wl -i ethN rssi/status/rate` **on the node** | the link every one of that node's clients depends on |
| WDS link RSSI | `wl -i wdsN rssi` on the router | router-side view of one peer link, and **not** the whole picture |
| conntrack | `/proc/sys/net/netfilter/nf_conntrack_*` | mesh nodes bridge rather than route, so theirs sit near zero |

Backhaul is the one worth watching. Everything a node's clients do crosses
that wireless link, so a weak one caps the node no matter how strong its
radio looks to the client sitting next to it.

**Measure it from the node, not from the router's WDS interfaces.** That was
the first implementation and it was wrong in a way that read as a fault.
AiMesh has more than one attachment mode: one node here holds three `wds`
interfaces on the router, the other attaches as an ordinary station and has
none at all. Charting `wds` therefore showed three links to one node and
nothing whatsoever for the other, which looks exactly like a node that lost
its backhaul. The truth was the opposite, the invisible node had the better
link:

```
node A   -54 dBm 2.4GHz + -68 dBm 5GHz    three wds interfaces, visible
node B   -56 dBm 5GHz, SNR 32, 1621 Mbps  no wds interface, invisible
```

Reading `wl -i ethN rssi` on each node gives one honest number per node
whichever mode it uses. A genuine uplink RSSI is negative; the root router
reports a positive magnitude because it has no uplink, which is the test
used rather than the mode string, since every radio claims `Mode: Managed`.

SNR and negotiated rate are charted beside RSSI because signal alone can look
healthy while a noisy channel holds the rate down, and that is the case worth
catching: link up, signal strong, everything behind the node still slow.

### This unit runs as a user, not root

Every other timer here runs as root. This one sets `User=` because the SSH
key that reaches the routers lives in a home directory and root would not
find it. That user must be in the `docker` group for the metrics write to
work.

That makes it the one unit where the install has to substitute **two**
things, the repo path and the user, which is why the install loop carries a
second `sed` expression. `scripts/check-unit-paths.sh` fails on a leftover
`User=youruser`, because systemd rejects it with "Failed to determine user
credentials" rather than anything mentioning a placeholder.

## TLS certificates (Let's Encrypt)

Traefik holds one wildcard certificate for `<domain>` + `*.<domain>`,
issued over the ACME DNS-01 challenge against Cloudflare. Every router is
attached to both the `web` (:80) and `websecure` (:443) entrypoints, and
the certificate is configured on the entrypoint rather than per-router, so
a new service inherits TLS from the moment its labels land -- nothing
per-hostname to remember.

DNS-01 rather than HTTP-01 for two reasons: a wildcard can only be issued
that way at all, and it needs no inbound port, so renewals keep working
whether or not the router is forwarding anything.

### The Cloudflare token

Zone -> Zone -> Read and Zone -> DNS -> Edit, scoped to this zone only.
The "Edit zone DNS" template in the Cloudflare UI grants exactly those two.
It is stored as a Docker secret and handed to Traefik by path, not value:

```bash
printf %s '<token>' | docker secret create cloudflare_dns_token -
```

`CF_DNS_API_TOKEN_FILE` in `docker-stack.yml` points at
`/run/secrets/cloudflare_dns_token`. lego (the ACME library Traefik
embeds) accepts a `_FILE` suffix on any of its provider variables, which
is what keeps the token out of the service's environment where
`docker inspect` would print it.

Do not use the Global API Key instead. It works, but it grants full
account access, and a scoped token is the same amount of work.

### Pi-hole had to move off 80/443 first

Pi-hole runs `network_mode: host` and FTL's admin webserver binds `:80`
and `:443` by default, so Traefik could not publish them. `docker service
update --publish-add` fails with "address already in use", which reads
like a Traefik problem and is not. `FTLCONF_webserver_port=8053o,[::]:8053o`
in `docker-compose.dns.yml` moves it, and the `pihole` service in
`traefik/dynamic/dynamic.yml` points at `:8053` to match.

Nothing was lost in the move. `dns.blocking.mode` is NULL here, so blocked
domains resolve to `0.0.0.0` and never reach that webserver -- it served
the dashboard and nothing else, and the dashboard arrives through Traefik.

Order matters when deploying this: Pi-hole first, so the ports are free,
then the stack. The other way round leaves Traefik's task crash-looping on
a port it cannot bind, which takes every web service down.

### Staging before production

`acme.caserver` points at Let's Encrypt's staging endpoint on first
deploy. Staging issues an untrusted certificate but has effectively no
rate limit, so a wrong token scope or a propagation timeout costs nothing.
Production allows 5 duplicate certificates per week for the same set of
names, and a wildcard covering 31 hostnames is one name set -- five failed
attempts and it is a week's wait.

Switch by changing two lines together in the `traefik` service:

```yaml
- --certificatesresolvers.letsencrypt.acme.caserver=https://acme-v02.api.letsencrypt.org/directory
- --certificatesresolvers.letsencrypt.acme.storage=/acme/acme.json
```

Both, not one. `acme-staging.json` holds the ACME *account key* as well as
the certificates, and a staging account is not valid against production;
reusing the file either errors or silently keeps serving the staging cert.
Separate files also mean the switch is reversible.

Confirm which one is live before trusting it:

```bash
docker exec $(docker ps -qf name=mediastack_traefik) \
  sh -c 'ls -la /acme; wc -c /acme/*.json'
echo | openssl s_client -connect localhost:443 -servername grafana.<domain> 2>/dev/null \
  | openssl x509 -noout -issuer -dates
```

A staging certificate says `(STAGING) Pretend Pear` or similar in the
issuer; production says `Let's Encrypt`.

### The ISP blocks inbound 443, so the direct path uses 32443

Plex needs to bypass Cloudflare (large media streams through the proxy
are the reason mobile playback failed), which means reaching Traefik
directly. The obvious way, forwarding 443, does not work on this
connection: the ISP is Wave Broadband, and inbound 443 never arrives.

The router is not at fault and neither is the host. The evidence, in the
order that settles it:

```bash
# the rule exists and is installed
ssh <router> 'nvram get vts_rulelist'
ssh <router> 'iptables -t nat -L VSERVER -n -v'

# the router holds the real public IP -- no CGNAT, no double NAT
ssh <router> 'nvram get wan0_ipaddr'
```

Then watch the DNAT counters across an external connection attempt. On
443 they do not move at all, so the packets never reach the router. On
32443, forwarded to ${COMMON_LAN_IP}:443, they do:

```
0  DNAT tcp dpt:443   to:${COMMON_LAN_IP}
3  DNAT tcp dpt:32443 to:${COMMON_LAN_IP}:443
```

So: `WAN 32443 -> ${COMMON_LAN_IP}:443`, and Plex's `customConnections` is
`https://plex.<domain>:32443`. Traefik needs no change -- the client
still asks for the same hostname, so the wildcard certificate is valid.
The 443 forward is left in place; it costs nothing and starts working if
the ISP policy ever changes. Do not use 8443, which the router's own
admin UI listens on.

### Plex's direct path depends on the router's DDNS record

`plex.<domain>` is a DNS-only CNAME to the apex, and the apex is an A
record holding the current WAN address. That indirection is deliberate:
the router's DDNS keeps the apex current, so Plex follows a changing IP
without anything else to update. A DNS-only CNAME resolves to its
target's underlying address rather than Cloudflare's, which is what makes
Plex bypass the proxy even though the apex itself is proxied.

The coupling to know about: **the apex must stay an A record.** It was a
CNAME to the tunnel until the DDNS script rewrote it, which it does
because `ddns_hostname_x` on the router is set to the bare domain. If the
apex is ever pointed back at the tunnel, Plex's direct path breaks with
it, and the DDNS script will fight the change on its next run anyway.

Two consequences worth remembering:

- `https://<domain>/` (the bare apex) no longer routes through the
  tunnel. Cloudflare proxies it to the origin on 443, which is not
  reachable, so it returns 522. Nothing is lost, because Traefik has no
  router for the bare apex and would answer 404 through the tunnel
  either way, but it is not a fault to go chasing.
- Because the apex is proxied to the origin, Cloudflare's edge can be
  borrowed as an outside client to test origin reachability:
  `curl --resolve <domain>:443:104.21.62.130 https://<domain>/`. A 522
  means the edge could not open a TCP connection to the origin.

The DDNS script itself runs from the `ddns-start` hook on WAN-up events,
not on a timer, plus a forced refresh every `ddns_refresh_x` days (21).
In practice it runs at least daily, because the router is on a scheduled
3 a.m. reboot.

### One hostname, three resolution paths

The same URL works from inside the house and from outside it, and inside
it deliberately does not leave the network. That is the point: a client
on the LAN streaming from Plex should not go out to the ISP and back to
reach a machine sitting on the same switch.

From inside the LAN, hostnames resolve three different ways:

| Hostname | Resolves to | Path taken |
|---|---|---|
| `<domain>` (apex) | `${COMMON_LAN_ROUTER}` | the router itself, answering its own DDNS name |
| `plex.<domain>` | the real WAN IP | out to the router, hairpinned straight back in |
| everything else | Cloudflare addresses | out to Cloudflare, back through the tunnel |

The middle row is the one that matters for latency. `plex.<domain>` is a
DNS-only record, so it resolves to the real public address even on the
LAN. A local client connects to it, the router recognises its own WAN
address, and loops the connection back in through the 32443 forward
without it ever reaching the ISP. Same hostname, same certificate, local
speed.

The apex behaves differently again: the router claims that name on the
LAN and answers with itself, so `https://<domain>/` from inside reaches
the router's admin server rather than anything in this stack.

### Testing external reachability, given the above

Hairpin is convenient and costs nothing, but it makes the obvious test
useless. A request to `plex.<domain>` from any machine on this network
returns a correct response from Traefik with a valid certificate whether
or not the outside world can reach it, because it never left the
network. Two tests that are genuinely external:

- **Cloudflare's edge.** The proxied apex makes Cloudflare connect back
  to the origin, so
  `curl --resolve <domain>:443:104.21.62.130 https://<domain>/` borrows
  the edge as an outside client. A 522 means the edge could not open a
  TCP connection to the origin.
- **A phone on cellular, wifi off.** The only easy way to reach a
  non-standard port such as 32443 from outside.

The tell is `ClientHost` in Traefik's access log. A private address such
as `${COMMON_LAN_ROUTER}` means the request came from inside, whatever hostname
it used; a genuine external client shows its own public address.

### Rate limiting keys on the client address, and why that is safe

`ratelimit` uses the default source criterion, the client address, which
is correct on both paths only because both entrypoints set
`forwardedheaders.trustedips=COMMON_EDGE_SUBNET`. Traefik resolves the tunnel's
`X-Forwarded-For` into the client address before any middleware runs;
verified in the access log, where every tunnel request has `ClientHost`
exactly equal to `Cf-Connecting-Ip`, including for distinct clients.

Do NOT set `sourceCriterion.requestHeaderName: Cf-Connecting-Ip` here.
That header only exists on requests that came through Cloudflare;
requests arriving directly on :443 have none, and Traefik groups every
headerless request into a single bucket. Measured: 400 concurrent direct
requests produced 160 x 429 while sharing one allowance.

Measured with the default in place: a burst from one address drew
163 x 429 while a request from a different address returned 200
immediately, so the buckets are genuinely per client. A real external
client (a phone on cellular) is logged with its own public address
rather than the router's, so the port forward preserves the source and
this holds on the direct path too.

If `forwardedheaders.trustedips` is ever removed, this silently collapses
into one shared bucket for everyone behind the tunnel.

### The HTTP -> HTTPS redirect is not independent

The `web` -> `websecure` redirect and the tunnel's origin scheme are a
single change. Adding the redirect on its own breaks the whole site.

If cloudflared's ingress still sends hostnames to `http://traefik:80`, a
redirect on the `web` entrypoint answers the tunnel's own request with a
302 to `https://`, which Cloudflare follows back into the tunnel, which
arrives on `:80` again. That is an infinite loop on all 31 hostnames at
once, and the fix is not reachable through the site it just broke.

The redirect and the tunnel origin change are one change, and both are
now in place:

1. `cloudflared/config.yml` sends every hostname to
   `https://traefik:443`, with `originRequest.originServerName` set to
   the apex. Without that, cloudflared sends `traefik` as SNI -- a name
   the certificate does not cover -- and the handshake fails before any
   routing happens. Traefik routes on the Host header, which cloudflared
   preserves, so one value serves every hostname.
2. The `web` entrypoint runs the `redirect-https@file` middleware and
   nothing else.

The redirect is deliberately NOT
`entryPoints.web.http.redirections.entrypoint`, which is the obvious way
to write it. Alongside `entryPoints.websecure.http.tls`, that builds a
catch-all router on `web` which Traefik then treats as a TLS router
reached without TLS, and answers **418 I'm a teapot** to every request on
:80 -- a real hostname and a nonexistent one alike. A `redirectScheme`
middleware has no such interaction.

The emergency tunnel is unaffected either way: it serves `ssh://`, not
http, so the recovery path never depended on this.

Inbound :80 and :443 do not reach this connection (see the 32443 section
above), so the redirect serves LAN clients and tunnel traffic rather than
anything arriving directly. Nothing needs :80 open regardless -- DNS-01
uses no HTTP validation -- though it does mean a bare `http://` URL typed
from outside fails to connect rather than redirecting.

## When the VPN reconnects

`qbittorrent` runs with `network_mode: service:vpn-client`, so it has no
network stack of its own. When gluetun reconnects it builds a fresh
`tun0`, and libtorrent
stays bound to the interface that is now gone. qBittorrent then reports
its OLD external address, sits at zero DHT nodes and transfers nothing,
while still looking connected in its own UI.

Observed: the exit IP moved and downloads stopped silently. Nothing
alerted, because the container was up, the mounts were fine and no log
line said anything. `docker restart qbittorrent` took it from
`firewalled / 0 DHT nodes` to `connected / 292 nodes / 18 MB/s`.

`scripts/vpn-watchdog.sh` on a two-minute timer closes that. It reads the
public IP from inside the tunnel, and on a change restarts every container
sharing the namespace and pushes to ntfy. Members are discovered from
Docker rather than hardcoded, which is why it kept working unchanged when
Sonarr, Radarr and LazyLibrarian moved out to the proxy, and why it would
keep working if another app moved in.

This used to be a four-app outage on every reconnect. Now it restarts
qBittorrent and nothing else: the *arrs stay up, keep their queues, and
keep talking to indexers through the proxy, which does not care that the
tunnel underneath it was rebuilt.

It does not use gluetun's control server (`/v1/publicip/ip` on :8000),
which would be the obvious source: every endpoint answers 401 on this
version, and enabling that auth means restarting gluetun, which drops all
four dependent apps -- the exact outage this exists to avoid. Making one
outbound request from inside the namespace is also a better test, since it
proves traffic actually leaves through the tunnel rather than proving
gluetun believes it should.

If no provider answers, it reports and restarts nothing: that means the
tunnel is down, and a restart does not fix a dead tunnel.

## File naming

Target scheme: `Title (Year) [1080p]`, spaces rather than periods.

Both apps ship with renaming **off**, which is why imports keep their
period-separated release names. Turning it on is the actual fix, and it is
not retroactive: existing files move only when you trigger a rename.

### Why a script is involved

Neither app has a bare-resolution token. The complete set is
`{Quality Title}`, `{Quality Full}` and the `{MediaInfo *}` family, and
none render a plain `1080p` -- `{Quality Title}` gives `HDTV-1080p`.

The native workaround does not survive contact either. Quality *titles*
are editable and `{Quality Title}` renders the title, so renaming them all
to `1080p` would need no script at all. Titles must be unique: setting
`HDTV-1080p` to `1080p` is accepted, setting `WEBDL-1080p` to the same
thing is silently refused and the old value stays. Only one quality per
resolution can carry the name.

So `scripts/arr/strip-quality-source.sh` lets the app name the file, then
rewrites `[Bluray-1080p]` to `[1080p]` and tells the app where the file
went. It is wired as a Custom Script connection on **Download, Upgrade and
Rename**. Rename matters: the app's format still says `[{Quality Title}]`,
so a manual "Rename Files" would otherwise put the source straight back.
With the trigger wired, the app immediately undoes its own work.

To fix files that predate this, or after any bulk operation:

```bash
docker exec radarr /scripts/strip-quality-source.sh --all
docker exec sonarr /scripts/strip-quality-source.sh --all
```

### TV folders

```
Show Name (2010)/
  S01/
    Show Name (2010) - S01E01 - Episode Title [1080p].mkv
  Specials/
```

Series folders cannot carry the resolution, and it is worth knowing why
the two apps fail differently. Radarr rejects a quality token in a folder
format outright, with a 400 naming the token. Sonarr accepts it and then
renders nothing: `The Series Title's! []`. A series folder is created when
the series is added, before a single file exists, so there is no quality
to resolve. It would also be a claim that does not survive a season
arriving at a different resolution.

Season folders are `S{season:00}`, chosen because that is what is already
on disk. `Season {season:00}` reads no better and would relocate every
episode in the library to say so.

### Two constraints worth knowing

**Quality tokens are rejected in folder names.** Radarr answers a folder
format containing `{Quality Title}` with a 400 naming the token, so
`Title (Year) [1080p]/` is not producible. Folders get `{Movie Title}
({Release Year})` and only the file carries the resolution.

**UrlBase is set to the hostname** on both apps (`radarr.<domain>`), so
every API path is prefixed and `/api/v3/...` answers 307. A PUT that
follows that redirect arrives with its body dropped and fails as an opaque
400. The script reads `UrlBase` out of `config.xml` rather than assuming
it is empty; anything else talking to these APIs needs to do the same.

### Music

The layout the tools maintain:

```
Artist/
  Albums/ Singles & EPs/ Live/ Compilations/ Remixes/ Other/
    Year - Album/
      NN - Title.ext            (multi-disc: DD-NN - Title.ext)
```

A one-off track with no album sits directly in its category folder, named
by title alone. Collaborations live under the first-named artist.

Lidarr cannot produce the category level. Its only type token,
`{Album Type}`, is the MusicBrainz *primary* type (Album / EP / Single);
Live, Compilation and Remix are *secondary* types with no token at all
(checked in its `FileNameBuilder`). So the work is split:

- **Lidarr names up to the album folder** (Settings, Media Management,
  renaming on):
  - Standard: `{Release Year} - {Album Title}/{track:00} - {Track Title}`
  - Multi-disc: `{Release Year} - {Album Title}/{medium:00}-{track:00} - {Track Title}`
- **`scripts/lidarr-file-categories.py` adds the category**, every 15
  minutes via `mediastack-lidarr-filer.timer`. For each track Lidarr has
  mapped that is not already under a category, it has Lidarr rename it
  into its album folder, moves that folder under Live if the album has
  that secondary type, else Remixes, Compilations, Other (soundtrack,
  spoken word, demo, ...), else Albums for primary Album and Singles &
  EPs for EP/Single. Then Lidarr rescans the artist and re-matches the
  moved files by their MusicBrainz ids. It never overwrites a file, never
  touches anything already filed, unmapped, or outside the artist's own
  folder, and holds a lock so two runs cannot overlap. Dry run by
  default; `--apply` to move.

**Never press Lidarr's "Rename Files" / "Organize" on an artist.** Its
format has no category level, and its rename preview lists every filed
track too, so it would pull every filed album back out to the artist
folder. The script only ever passes it unfiled track ids.

**Lidarr settings that matter here, and why:**

- *Write Audio Tags*: **For new downloads only**, not Sync. Sync
  rewrites the tags inside existing files whenever it matches them, and a
  wrong match (bootlegs and live recordings are the usual victims)
  becomes a wrong title in every player.
- *Settings > Metadata > Kodi (XBMC) / Emby*: **on, Album Images
  only**. The one metadata writer that saves a `cover.jpg` into each
  album folder; the filer moves it along with the album. Its NFO files
  and artist images stay off: nothing here reads them. It writes only
  when Lidarr downloads a cover, so new imports get one but a refresh
  does not backfill albums whose covers were already cached. Those sit in
  `.appdata/lidarr/MediaCover/Albums/<album id>/cover.jpg` and can be
  copied into place.
- *Watch Root Folders for file changes*: **off**. Any change Lidarr did
  not make itself (a filer move, a tag write) queues a rescan of the
  whole root folder with "add new artists" on, and those pile up. The
  filer rescans the artists it touches instead. Lidarr's cancel on a
  queued command returns 200 and does nothing; queued commands also
  survive a restart.
- *Artist paths* must be the real folder. An artist whose path differs
  from the folder on disk by case or punctuation (`Pink Floyd` vs `PINK
  FLOYD`) is silently never scanned.
- One non-UTF-8 filename aborts a whole Lidarr library scan: .NET cannot
  open it, and the exception kills the command. Check with a walk that
  tries to decode every name as UTF-8.
- A file that vanishes mid-scan kills it the same way, so the filer
  skips its run while Lidarr has a rescan, artist refresh or rename queued
  or running. Moving a fresh import under a full rescan is exactly how
  that happens.

**Tags: beets is the authority** (`beets/config.yaml`). In beets 2.x
MusicBrainz lookup is itself a plugin, and an explicit `plugins:` list
without `musicbrainz` leaves beets with no metadata source: every album
evaluates 0 candidates and is skipped, silently. A tag-writing pass runs
as an overlay (write on, 85% match bar, bootleg and demo names in
`ignore:`), with every file's tags snapshotted first and a post-check
that restores any album where a track title turned into a different
song: the signature of a wrong release. Anything below the bar is left as
it was. Bootleg and demo releases are not kept at all; no tagger matches
them correctly.

**Tags are what actually matter here.** Navidrome and Plex build their
libraries from `artist`, `album`, `title`, `track` and `date`, not from
paths. Folder layout is for browsing the filesystem, which is also why
imports are filed by reading tags rather than trusting folder names.

**Navidrome splits an album whose tracks disagree on album-level tags.**
Its album identity is the MusicBrainz release id when a track has one,
otherwise album artist, album name and release date. Lidarr's tag sync
writes release ids and dates only to the tracks it matched to a release,
so a deluxe folder matched to the standard release shows up as two
albums: the matched tracks, and the rest. The fix is to make every track
in the folder carry the same album-level tags (album, album artist,
dates, MusicBrainz album ids), copied from a matched track. Track-level
tags stay as they are.

Three folder shapes look identical from outside and need telling apart:

| Shape | Looks like | Correct handling |
| --- | --- | --- |
| discography | folder of album folders | move the contents up |
| album with parts | `CD1`, `CD2`, `Cover`, or split by composer | move the folder whole |
| release wrapper | one album folder inside a `[Hunter] Mp3 320kbps` shell | move the contents, which strips the wrapper |

Treating the second as the first scatters `CD1` and `Beethoven` into the
library as if they were albums.

**Lyrics** come from two places. Navidrome's `nd-lyrics` plugin
(Settings, Plugins) looks songs up on LRCLIB when a client asks and
caches them, but only Navidrome sees those. `scripts/fetch-lyrics.py`
writes them to disk instead, as `<track>.lrc` (synced) or `<track>.txt`
(plain) beside each file, which Navidrome reads first and Plex reads at
all. It never writes to audio files, skips tracks that already have
lyrics, and remembers LRCLIB misses for 30 days, so re-running it only
asks about new music. The first full pass takes hours.

**Cover art is kept in the music library**, unlike Movies and TV. Plex's
music section still has `useLocalAssets` on and Navidrome reads folder
images, so beets' `fetchart` writes a `cover.jpg` beside the tracks. Only
text junk is removed.

### AudioMuse-AI (Navidrome Instant Mix)

[AudioMuse-AI](https://github.com/NeptuneHub/AudioMuse-AI) analyses every
track's audio (MusiCNN, CLAP) and answers "what sounds like this". The
[audiomuseai Navidrome plugin](https://github.com/NeptuneHub/AudioMuse-AI-NV-plugin)
feeds that into Navidrome's Instant Mix, artist Radio and similar-artist
info, in the web UI and in clients that use `getSimilarSongs`
(Symfonium, Substreamer, Tempus, Feishin).

| Piece | Where |
|---|---|
| Flask API/UI, worker, Postgres | `docker-compose.audiomuse.yml` (GPU, standalone like Tdarr) |
| Plugin `.ndp` | `scripts/navidrome-audiomuse-plugin.sh` into `.appdata/navidrome/plugins` |
| DB password, JWT secret | `secrets/audiomuse.env`, from `scripts/init-secrets.sh` |
| Web UI | `audiomuse.<domain>`, Authentik application `audiomuse`, Admin only |

Core image and plugin are pinned as a pair (3.6.0 / v10). Upstream's own
docs say a version mismatch between the two is the most common failure,
so bump them together.

**Networking.** AudioMuse pulls every track over Navidrome's Subsonic
API, and the plugin inside Navidrome calls AudioMuse back. They share a
dedicated `music` overlay, not `internal`: Navidrome trusts
`X-authentik-username` from `internal`'s subnet, and AudioMuse has no
business being able to assert a username. On `music` it signs in with a
real Navidrome account like any client. It has no local-folder mode, so
the whole library streams through Navidrome once for the first analysis.

**Setup, in order** (the credentials are yours to enter, none of it is
in a file):

1. In Navidrome, create a regular (non-admin) user for AudioMuse.
2. `cloudflared tunnel route dns mediastack audiomuse.<domain>`
3. Open `audiomuse.<domain>`. The setup wizard asks for the media
   server: Navidrome, URL `http://navidrome:4533`, and the account from
   step 1. Then set AudioMuse's own admin login and an **API token**.
4. Start an analysis from the main page and let it finish. Nothing is
   similar to anything until it has.
5. In Navidrome, Settings, Plugins: enable **AudioMuse-AI**, set the API
   URL to `http://audiomuse-ai-flask:8000` and paste the same API token.

**Settings changed from AudioMuse's defaults** (in its database, so a
rebuild must set them again in its Settings page):

| Setting | Value | Why |
|---|---|---|
| `AI_MODEL_PROVIDER` / `OLLAMA_SERVER_URL` / `OLLAMA_MODEL_NAME` | `OLLAMA`, `http://ollama:11434/api/generate`, `qwen3.5:4b` | Instant Playlist and playlist naming. Flask and worker sit on Ollama's private `ai` bridge. Choose a model sized for available VRAM |
| `PER_SONG_MODEL_RELOAD` | `False` | Avoids needless model reloads when models fit available VRAM |
| `LYRICS_API_1_URL_TEMPLATE` | `https://lrclib.net/api/get` | Lyrics from LRCLIB (artist + title lookups); Whisper only transcribes what it does not know |
| `API_TOKEN` | in `secrets/audiomuse-api-token.txt` | The token the Navidrome plugin sends |

The last two took analysis from about 32 s to about 7 s per track.

**Scheduled Tasks** (also in its database): *Analysis* at `0 3 * * *`.
There is no schedule by default, so without it music added after the
first run is never analysed and never shows up in Instant Mix. Analysis
skips tracks it already has, and a schedule that fires while another
main task runs is skipped and retried when that task ends. Its log
timestamps are in the container's local time, not UTC.

*Cleaning* cannot be scheduled. Run it from its page after removing
music: it unbinds tracks Navidrome no longer has, and deletes them from
the catalogue only when the delete option is ticked
(`CLEANING_CATALOGUE` sets the default). Until then Instant Mix can offer
songs that no longer play.

`ND_AGENTS` puts `audiomuseai` first; Navidrome takes sonic similarity
from the first agent that offers it. To check it end to end: Similar
Song on a track in AudioMuse's UI, then Instant Mix on the same track in
Navidrome. Both should show up in AudioMuse's Flask log, and Navidrome's
log should show `plugin=audiomuseai` with no errors.

### Music requests (Ombi)

Seerr has no music support yet (being rebuilt upstream in small pieces,
aimed at 2027), so Ombi handles music requests only. Movies and TV stay
in Seerr. Approved requests go to Lidarr, download like any other album,
and the category filer puts them in the right folder.

**Approval is by role.** A request skips approval only for users with
the *Auto Approve Music* role. New accounts get the default roles set in
Ombi (User Management, default settings): *Request Music* and nothing
else, so the kids can ask for music, cannot request movies or TV there,
and every request waits for an admin. Per-user music request limits live
on the same page.

**Sign-in is Authentik, via header auth.** Ombi reads
`X-authentik-username` and logs that user in, creating the account on
first visit (`HeaderAuthCreateUser`). Ombi does not check where the
header came from, which is why it is on `internal` with its one router
behind `authentik@file`, and reaches Lidarr over its own `requests`
overlay instead of `edge`. The Authentik application `ombi` is bound to
Admin, Contributor and Family.

Setup, once:

1. `cloudflared tunnel route dns mediastack ombi.<domain>`
2. Open `ombi.<domain>` and run the wizard. Name the admin account
   exactly like your Authentik username, so header sign-in lands on it.
3. Settings, Lidarr: `http://lidarr:8686`, Lidarr's API key, root folder
   `/music`, the quality and metadata profiles you use. Enable it.
4. Settings, Authentication: enable header authentication with header
   `X-authentik-username` and "create user if not found".
5. User Management, default settings: roles *Request Music* only, and a
   music limit if you want one. Give your own account *Auto Approve Music*.

### Repairing music tags and artwork (beets)

Audited across 7,583 tracks:

```
missing embedded art  4,733       album folders with no cover image at all  411
missing date            406       missing title   117
missing track           289       missing album   115
                                  missing artist   84
```

So the gap is overwhelmingly artwork, not metadata. Core tags are largely
fine. Navidrome and Plex both fall back to a folder image when there is no
embedded one, so writing `cover.jpg` beside the tracks is what actually
fixes a blank tile.

`beets` does this and Lidarr does not: Lidarr organises and renames, it
never repairs tags, which is why the gap exists despite Lidarr running.

**It is configured for tags and artwork only.** The three lines that
matter are in `beets/config.yaml`:

```yaml
import:
  copy: no       # never duplicate into a new tree
  move: no       # never relocate
  write: yes     # do write corrected tags into the files
```

beets' default is to take ownership of the library and impose its own
layout, which would delete the hand-built Artist/Albums/Live/Singles
structure. There is deliberately no `paths:` block either, so a stray
`beet move` has nothing to reorganise toward.

The config is bind-mounted from the repo rather than living in the volume,
so that guard is visible in git instead of being a setting somebody could
change without leaving a trace.

There is no schedule and no web UI. Retagging on a timer is how good tags
get silently overwritten by a bad match at 3am. Run it by hand:

```bash
B=$(docker ps -qf name=mediastack_beets)
docker exec -it $B beet version          # confirm all 7 plugins load
docker exec -it -u abc $B beet import -A /music   # -A: no autotag, index only
docker exec -it -u abc $B beet fetchart           # this is what searches the web
```

An as-is (`-A`) import only records art already on disk: fetchart
deliberately skips its web sources for as-is imports. The separate
`beet fetchart` run is the one that queries Cover Art Archive, iTunes and
the rest.

### Two things that make the artwork pass safe

**`scrub: auto: no` is load-bearing.** With `auto: yes`, scrub runs during
import and rewrites every audio file, turning an artwork-only pass into a
full library rewrite. Caught on a single test album whose mp3 mtimes
changed during a run that was only supposed to index. Combined with
`import.write: no`, the art pass cannot modify audio at all. Verify with a
size and mtime fingerprint before and after running it.

**Run it as the app user, not root.** `docker exec` defaults to root, and
a cover written that way lands as `-rw------- root:...`, which Navidrome
and Plex cannot read because both run as PUID 1000. The artwork exists and
is invisible. Always:

```bash
docker exec -u abc $(docker ps -qf name=mediastack_beets) beet fetchart
```

Result of the first pass: album folders with art went 341 to 402, 316
`cover.jpg` written, no audio touched. The remainder are mostly releases
with no album tag to search on.

One trap worth knowing: `fetchart`'s `sources` and `cover_names` must be
YAML **lists**. Written as a space-separated string, beets 2.x reads the
whole line as one source name and the plugin refuses to load. Nothing says
so at runtime; the only symptom is `fetchart` missing from `beet version`.

### Ebooks

LazyLibrarian collects them; **Audiobookshelf reads them**. It has had an
ebook reader for some time and can email a book to a Kindle, so a second
service is not warranted:

```
COMMON_MEDIA/EBooks  ->  /books   (Audiobookshelf)
                     ->  /books   (LazyLibrarian, its ebook_dir)
```

Add it in Audiobookshelf as a second library of type **Books** pointing at
`/books`.

Revisit that choice if the shape of the collection changes. **Kavita** is
markedly better once comics or manga are involved, and **Calibre-Web** is
the one to pick if format conversion, heavy metadata editing or a proper
OPDS catalogue start to matter. Neither is worth running for a handful of
files that Audiobookshelf already serves.

One thing worth fixing at the source: everything collected so far is PDF,
which is the worst format to actually read on a phone or e-reader, since
it has a fixed page size and cannot reflow. EPUB is the format to prefer
in LazyLibrarian's search settings; the reader quality difference is
larger than any server choice here.

## Metadata Plex should ignore

Release groups leave things next to the video: `www.YTS.MX.jpg`,
`YTSProxies.com.txt`, `donate_to_help.txt`, screenshot folders, and
`tvshow.nfo` written by other tools. A loose image in a movie folder is
the one that actually bites, because Plex will happily use it as the
poster.

Three settings decide whether any of it reaches Plex, and all three are
now set so none of it does:

| Where | Setting | Value |
| --- | --- | --- |
| Radarr / Sonarr | `importExtraFiles` | false |
| Radarr / Sonarr | metadata writers | all disabled |
| Plex, Movies and TV | `useLocalAssets` | **false** |

The Plex one is the decisive one. With it on, Plex reads `.nfo` files and
loose artwork from the media folder; with it off it uses TMDB/TVDB only
and cannot be confused by anything sitting beside the file. The trade is
that deliberate local `poster.jpg` / `fanart.jpg` stop working too, which
is the point rather than a side effect.

There is a fourth layer, because "Plex ignores it" still leaves it on
disk. `strip-quality-source.sh` deletes junk from the media folder on
import: `jpg jpeg png gif bmp nfo txt url sfv md5 srr exe lnk`, recursively,
then removes the directories it emptied. Recursive matters -- release
"Screens" and "Proof" folders put their images one level down, and a
shallow sweep leaves exactly the artwork Plex is most likely to latch on
to. Subtitles are not in the list: `srt`, `sub` and `idx` are kept.

Posters are added deliberately through Plex afterwards, never by whatever
happened to be in a torrent. Nothing between the download and the library
puts one there.

Note on repairing artwork that is already wrong: a **forced** metadata
refresh (`?force=1`) re-fetches everything and discards metadata you have
corrected by hand. A plain scan does not. Refresh individual items from
the Plex UI rather than forcing a whole library.

## Flood

A second web UI for qBittorrent at `flood.<domain>`, beside qBittorrent's
own rather than replacing it. Both drive the same daemon, so a torrent
added in one appears in the other.

It sits in the Swarm stack, not the download compose, because it needs no
VPN: it calls qBittorrent's HTTP API and never talks to trackers or peers.
Behind gluetun it would route UI traffic through the tunnel for nothing and
tie its uptime to the VPN. It reaches the client through the `qbittorrent`
network alias that vpn-client registers on `edge`, since a container
sharing another's network namespace has no identity of its own.

Three things that cost time here:

**No credentials are stored, deliberately.** qBittorrent's
`WebUI\AuthSubnetWhitelist` is `COMMON_EDGE_SUBNET`, so requests
from there are already authorised by source address. `FLOOD_OPTION_qbuser`
and `qbpass` are still set because Flood's config schema requires the full
triple; omitting them fails with an opaque `invalid_union` error naming
Deluge, because Flood cannot tell which client was intended from a partial
option set. The values are placeholders, not secrets.

That whitelist cuts both ways: anything on `edge` can drive qBittorrent
unauthenticated, so the gate that matters is `authentik@file` on the
router. `FLOOD_OPTION_auth=none` means Flood keeps no user database, which
is safe only because that middleware is there.

**The image runs as uid 1001**, which owns nothing else in this stack and
cannot write a freshly created volume. It is pinned to `COMMON_PUID`
instead, and the volume chowned to match, or it restart-loops on
`Failed to access runtime directory /config`.

**The volume needs an explicit `name:`.** Without one Swarm creates
`mediastack_flood_data`, and `scripts/backup-local.sh` lists volumes by
name, so the prefix would quietly drop it from the backup set. That also
wasted a debugging cycle: the chown was applied to the unprefixed volume
while the service used the prefixed one.

A new hostname needs its own CNAME, the wildcard ingress does not create
one:

```bash
cloudflared tunnel route dns mediastack flood.yourdomain.com
```

## Transcoding

UHD remuxes are large and mostly video. Re-encoding can save substantial
space, but quality targets and retained audio/subtitle tracks should be
chosen for each library.

Two tools, for two different jobs.

### Tdarr (the library)

Server and node in one container at `tdarr.<domain>`, behind the authentik
middleware with no exception: it rewrites files in place, and its own login
is a paid feature, so forward-auth is the whole of its security.

It lives in `docker-compose.tdarr.yml` rather than the Swarm stack for the
same reason as Plex and Ollama: `docker stack deploy` silently ignores GPU
reservations. A node deployed into the stack comes up, accepts jobs, and
encodes every one on the CPU, with nothing reporting that the GPU is idle.
On this hardware that is the difference between an hour and roughly a day
per film.

```bash
./scripts/deploy.sh tdarr
cloudflared tunnel route dns mediastack tdarr.yourdomain.com
```

The CNAME is not optional: the wildcard tunnel ingress routes the
hostname but does not create DNS for it.

The GPU is shared with Plex transcoding and Ollama, and Turing caps
concurrent NVENC sessions, so the node runs one GPU transcode worker and
nothing else. Worker limits live in Tdarr's database, not in any file
here; a fresh install starts at zero and processes nothing. Scheduling
long library sweeps outside streaming hours is worth doing.

The scratch directory is on the media array rather than the OS SSD, which
does not have room for a 4K remux in progress.

#### The shrink flow

One flow, "Shrink oversized video", re-encodes files whose video bitrate is
high for their resolution and leaves everything else alone. It lives in the
repo, not just in Tdarr's database:

| File | What it is |
|---|---|
| `tdarr/flows/shrink-decide.js` | Decision step: thresholds, encoder settings, audio handling |
| `tdarr/flows/shrink-restore.js` | Calls the restore script after the encode |
| `tdarr/flows/shrink-frames.js` | Fails the flow if the new file has fewer video frames than the original; the duration check alone misses a cut video track because audio keeps the container length |
| `tdarr/flows/restore-dynamic-hdr.sh` | Re-injects Dolby Vision and HDR10+ (mounted at `/opt/shrink`) |
| `scripts/tdarr-shrink-flow.py` | Writes the flow and libraries into Tdarr through its API |
| `scripts/tdarr-hdr-tools.sh` | Installs pinned static `dovi_tool` / `hdr10plus_tool` into `.appdata/tdarr/bin` |

```bash
scripts/tdarr-hdr-tools.sh                     # once, and after bumping a version
scripts/tdarr-shrink-flow.py                   # after editing anything in tdarr/flows
scripts/tdarr-shrink-flow.py --libraries movies,tv
scripts/tdarr-shrink-flow.py --pause movies,tv
```

Edits made in the Tdarr UI are overwritten the next time the script runs.

| Resolution | Re-encode when video is above | cq | Bitrate cap |
|---|---|---|---|
| 2160p (width 3200+) | 12 Mbps | 28 | 8 Mbps |
| 1080p (width 1600+) | 8 Mbps | 26 | 4 Mbps |
| 720p (width 1100+) | 4 Mbps | 26 | 2 Mbps |

SD, interlaced, AV1/VP9 and non-4:2:0 sources are skipped. The numbers come
from a VMAF sweep against library sources: cq 28 held 96.4 to 96.8 on 4K
HDR (native-resolution 4K model) and cq 26 held 95.5 on 1080p. The cap only bites on grain and dark
scenes, which is where NVENC spends the most bits.

Every audio and subtitle track is kept. Lossy audio is copied; lossless
tracks (TrueHD, DTS-HD MA, FLAC, PCM) become E-AC-3 640k, which drops
Atmos height objects. Resolution and HDR are never changed.

HDR, unlike `transcode.sh` below: Tdarr's jellyfin-ffmpeg build does pass
mastering-display and content-light metadata through `hevc_nvenc`, so
HDR10 survives the encode on its own. Dolby Vision and HDR10+ do not, so
`restore-dynamic-hdr.sh` extracts them from the original, checks frame
counts, injects them, remuxes with mkvmerge and verifies the DV
configuration record is present. If that fails the flow fails, and a DV
original is never swapped for an HDR10-only copy. DV profile 5 has no
HDR10 base layer and is skipped outright.

The output keeps the source's extension, since a new one would orphan the
file from Sonarr and Radarr. So AVI and WebM, which cannot carry HEVC, are
skipped, and so is Dolby Vision outside MKV, because the restore remuxes to
MKV. `.m4v` is written with `-f mp4`: from that extension ffmpeg picks its
`ipod` muxer, which rejects HEVC and fails the job.

The result replaces the original only if its duration is within 0.5% and
its size is 5 to 85% of the original. Over 85% is not a failure: not enough
was saved, so the flow ends and the original stays. Replacement renames over the path,
so a hardlink elsewhere keeps the old copy. New files are held an hour
after they appear so the *arrs and Bazarr are done with them.

Tdarr's stored ffprobe has no stream side data and its MediaInfo scan
came back empty, so the decision step runs its own ffprobe for Dolby
Vision rather than trusting either.

Tdarr ships with a global "run mkvpropedit" setting on. Before any flow
runs, it rewrites the statistics tags of every MKV it picks up, in
place, including files the flow then leaves alone. In-place means the
inode a seeding torrent shares by hardlink, and it took up to 3.5
minutes per large file. `scripts/tdarr-shrink-flow.py` turns it off
every run. Two files were touched before it was caught, both
single-link, so no torrent was affected.

**Dashboard.** Grafana's *Media Conversions* board
(`grafana/provisioning/dashboards/conversions.json`) shows space saved,
the queue by state, the job running now with its fps and time left, the
latest re-encodes with before/after sizes, failed jobs, and the GPU's
utilization, VRAM, NVENC sessions, temperature and power. The GPU panels
count Plex's transcodes too, since it is the same card. Data comes from
`scripts/conversions-exporter.py` every minute
(`mediastack-conversions-exporter.timer`), which only makes small Tdarr
API calls: the statistics record, library settings, node list, and
status-table counts. Pulling the file database would mean tens of
megabytes of ffprobe data a minute. Alerts are in
`prometheus/rules/conversions.yml`, including `TdarrNoWorkers` for the
state this stack was found in: libraries enabled, zero workers, nothing
processed and nothing said.

### scripts/transcode.sh (one file)

```bash
scripts/transcode.sh <file> [--cq 28] [--1080p] [--replace] [--no-dv]
```

Keeps one audio track (highest channel count, re-encoded to E-AC3 if the
source is lossless, since keeping TrueHD leaves several GB of audio on a
file whose whole point is being small) and English text subtitles only.
It verifies output duration against the source before anything replaces
anything, and leaves the original alone unless `--replace` is passed.

NVENC rather than CPU x265. x265 gives better quality per bit, but a
6-core Xeon E5-1650 v3 manages single-digit fps at 2160p. For shrinking
remuxes that trade is worth making; for archival masters it would not be.

**HDR needs care, and none of it is automatic.** NVENC carries no HDR
metadata through an encode:

- Colour tags (bt2020 / smpte2084 / bt2020nc) are set explicitly. Without
  them the output is tagged SDR and plays washed-out grey on an HDR
  display.
- Mastering-display and content-light values cannot be passed to
  `hevc_nvenc` at all, which accepts no `master_display` or `max_cll`
  option. They are read off the source and written into the MKV container
  with `mkvpropedit` afterwards.
- Dolby Vision and HDR10+ are extracted from the source and injected back
  into the encoded stream, which costs no second encode: both ride in SEI
  units between slices. Needs `dovi_tool` and `hdr10plus_tool` on PATH;
  without them the output is static HDR10 and says so.

DV profile 7 is dual-layer, and a single-layer re-encode has nowhere to
put the enhancement layer, so the RPU is converted to profile 8.1. That is
lossless only when the enhancement layer is MEL, carrying no real
residual, which is what these remuxes use. An FEL source keeps picture
data there; the profile is read from the RPU and reported rather than
assumed.

Frame counts are compared before injection. A mismatch does not fail
loudly, it silently desyncs the metadata against the picture for the
length of the film, so on a mismatch the stage is skipped.

## Where app config lives (.appdata)

Every app's runtime config is a directory under `.appdata/` in this repo,
bind-mounted into the container. It used to be Docker named volumes, which
put everything under `/var/lib/docker/volumes/<name>/_data` owned by root:
editing anything meant `docker exec`, and some things were simply not
possible. Installing a Navidrome plugin means dropping a `.ndp` file into
its `plugins/` folder, and there was no way to put a file there.

`COMMON_CONFIG` in `.env` points at it. It must be an absolute path, since
Swarm does not resolve bind paths relative to the compose file.

### Why here and not COMMON_APPDATA

The obvious home was `/mnt/Media/.appdata`, where immich, ollama and tdarr
already keep theirs. It is the wrong place for anything an app trusts: the
`files` service serves `/mnt/Media` **read-write**, and these directories
hold an *arr's `config.xml` with its API key, Pi-hole's admin config,
Portainer's store. A config an app trusts must not be editable from a file
browser that other people can reach.

The repo directory is served by nothing, so `.appdata` is reachable over
SSH and nothing else. It is `chmod 700`, and gitignored: this is runtime
state holding credentials, not declarative config.

### Naming

The directory drops the volume's redundant suffix, since the parent already
says what these are: `navidrome_config` became `.appdata/navidrome`. Apps
with more than one volume nest rather than collide, so CrowdSec is
`crowdsec/config` and `crowdsec/data`, and Pi-hole is `pihole/config` and
`pihole/dnsmasq`.

### What is still a named volume, and why

Six things, all of them stores you would never hand-edit:

| Volume | Why it stays |
|---|---|
| `postgres_data`, `authentik_data` | Authentik's database. Bind-mounting a Postgres data directory invites permission and fsync problems for no benefit |
| `immich_db_data`, `pinepods_db_data` | Same, for Immich and PinePods |
| `prometheus_data`, `loki_data` | Metrics and logs, not config. Loki is excluded from backups entirely |
| `traefik_acme` | `acme.json` must be mode 600 or Traefik refuses to start. Nothing here is worth hand-editing, and getting it wrong takes the whole site down |

### What you can actually edit without sudo

Not everything, and that is inherent to how the apps run rather than
anything about the move. Each container writes as whatever uid it runs as,
so the files it creates are owned by that uid.

Fully yours (uid 1000, edit freely): sonarr, radarr, lidarr, bazarr,
prowlarr, lazylibrarian, navidrome, qbittorrent, seerr, tautulli,
cleanuparr, flood.

Needs `sudo` for at least some files: portainer, ntfy, diun, organizarr,
open_webui, files, browse (all root), grafana (472), alertmanager
(nobody), and parts of plex, pihole, crowdsec, tdarr, audiobookshelf,
beets, recyclarr, suricata, Home Assistant, and Scrutiny.

### Backups

Both scripts cover `.appdata` and `COMMON_APPDATA` alongside the six
remaining volumes. Two things worth knowing if you touch that code:

This includes Home Assistant configuration/history and both Scrutiny
stores because they live under `COMMON_CONFIG`.

The `.appdata` tarballs are made **inside a container as root**, not with
the host's `tar`. Host tar runs as the invoking user and, combined with
`--ignore-failed-read`, would skip every root-owned file and still exit 0,
producing a tarball that looks complete and silently is not.

Adding `COMMON_APPDATA` closed a gap that predated all of this: both
scripts iterated named volumes only, so Immich's managed store and Tdarr's
config were omitted. Ollama's subdirectory is deliberately skipped because
model weights come back with a single `ollama pull`.

### Removing the old volumes

The migration deliberately leaves every original volume in place. They are
the fallback, and deleting them is where migration stops being reversible.

`scripts/cleanup-migrated-volumes.sh` is that deletion, gated. The
condition is **three successful off-site backup cycles since the
migration**, not three days: those differ exactly when it matters, since
a week of failed backups still looks fine on a calendar while the old
volumes are quietly the only intact copy. It counts restic snapshots
newer than the `.appdata/.migrated-at` marker.

```bash
scripts/cleanup-migrated-volumes.sh --status   # where things stand
scripts/cleanup-migrated-volumes.sh            # dry run
scripts/cleanup-migrated-volumes.sh --force    # actually remove
```

Per volume it also requires that nothing mounts it and that the matching
`.appdata` directory is non-empty. Volumes it does not know about are
ignored entirely: the list of what was migrated is explicit, because an
earlier version inferred it by stripping the volume's trailing word, and
that mapped `suricata_logs` onto `.appdata/suricata` and `tdarr_logs`
onto `.appdata/tdarr`, offering two live log volumes for deletion.

Expect a few to report "still mounted by a container" for a while. Exited
Swarm task containers from previous deploys keep a reference to their
volumes; `docker container prune` clears those and makes them eligible.

### Migrating another volume

`scripts/migrate-volume-to-appdata.sh <volume>[:<dest>]` copies and
verifies by file count and byte total; it does not touch the stack or
redeploy, so the copy can be checked before the mount is switched. It
refuses to run against a volume a container still holds open, because
copying a live SQLite file gives you something that looks fine and is
subtly torn.

Stop the service first and **confirm the container is actually gone**.
`docker service scale <svc>=0` returns before the container exits, and has
been seen reporting `0/0` while the container was still `Up`.

## Backups

- **Local** (`scripts/backup-local.sh`): tars every app's config
  directory to `<backup-root>/local/<timestamp>/`, keeps 14 days.
- **Databases** (`scripts/dump-databases.sh`, called by both jobs): a
  logical `pg_dump` of Authentik's, PinePods' and Immich's Postgres,
  written beside the tarballs and into the restic snapshot at
  `/data/dbdumps`. See "Why the databases get dumped as well" below.
- **Off-site** (`scripts/backup-offsite.sh`): same volumes, via
  `restic` to Backblaze B2, encrypted. Needs `secrets/restic.env`
  (git-ignored) first:

  ```
  RESTIC_REPOSITORY=b2:your-bucket-name:mediastack
  RESTIC_PASSWORD=<pick a strong password -- losing it loses the backup>
  B2_ACCOUNT_ID=<Backblaze application key ID>
  B2_ACCOUNT_KEY=<Backblaze application key>
  ```

Both run on a schedule via the unit files in `systemd/` (local nightly
at 02:00, off-site at 04:30):

```bash
sudo cp systemd/mediastack-backup-local.{service,timer} \
        systemd/mediastack-backup-offsite.{service,timer} \
        /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now mediastack-backup-local.timer mediastack-backup-offsite.timer
```


### Every timer, in one place

Several of these had install instructions scattered across other sections
and several had none at all, which meant following this README left you
without backup verification, without the VPN watchdog, and without log
trimming. All twelve:

| Timer | Schedule | What it does |
|---|---|---|
| `mediastack-backup-local` | daily 02:00 | Tars config into `<backup-root>/local/`, keeps 14 days |
| `mediastack-backup-offsite` | daily 04:30 | restic to B2, encrypted, plus the database dumps |
| `mediastack-verify-backups` | Sun 07:00 | Integrity, file restore, database restore. Deliberately after the off-site run so it verifies the newest snapshot |
| `mediastack-media-watchdog` | every 6h | Compares the media trees against the apps that index them |
| `mediastack-ai-digest` | daily 07:45 | Summarises findings and firing alerts to ntfy |
| `mediastack-vpn-watchdog` | every 2 min | Restarts qBittorrent when the tunnel's exit IP changes |
| `mediastack-authentik-watchdog` | every 5 min | Exports Authentik account state so a new account raises an alert |
| `mediastack-crowdsec-geo` | every 15 min | Exports CrowdSec alert sources with coordinates for the IDS world map |
| `mediastack-router-exporter` | every 2 min | Collects CPU, memory, temperature, throughput and client counts from all three AiMesh routers over SSH |
| `mediastack-prowlarr-metrics` | every 15 min | The real measurement: summarises Prowlarr's own query outcomes per indexer and solver |
| `mediastack-lidarr-filer` | every 15 min | Files new Lidarr albums into Albums / Singles & EPs / Live / Compilations / Remixes / Other |
| `mediastack-conversions-exporter` | every 1 min | Tdarr queue, progress and savings plus GPU load, for the Media Conversions dashboard |
| `mediastack-trim-logs` | hourly | Caps runaway container logs |

```bash
./scripts/install-units.sh
```

That script substitutes the repo's real path and your user rather than copying
verbatim, which matters: the shipped units carry `/home/youruser/...` and a
plain `cp` installs units that point at a directory which does not exist. They
fail on first fire, and a timer that has never fired looks identical to one
that has nothing to report.

Check them with `systemctl list-timers 'mediastack-*'`. A `LAST` column of
`-` on something that should have run by now means it was installed but
never succeeded.

### After an NVIDIA driver update

Until the reboot, the old kernel module stays loaded under the new
userspace, so `nvidia-smi` on the host reports a version mismatch and no
new GPU container can start. Containers that were already running keep
working on the old libraries. Worse, the pacman hook's regenerated CDI
spec (`/etc/cdi/nvidia.yaml`) can name library files the same update
replaced, and then GPU containers fail to start even after the reboot.
`mediastack-nvidia-cdi.service` regenerates the spec at every boot before
dockerd starts; install it once (instructions in the unit). To check a
spec before rebooting, confirm that every path it mounts exists:

```bash
grep -oE 'hostPath: \S+' /etc/cdi/nvidia.yaml | awk '{print $2}' | sort -u |
  while read -r p; do [ -e "$p" ] || echo "missing $p"; done
```

### Why the units are tracked, and not `.example`

`cloudflared/config.yml` and `homer/config.yml` are gitignored with
`.example` twins because they are bind-mounted into containers, so the real
file with the real domain has to exist in the repo directory. Systemd units
are not read from the repo at all; they are copied to `/etc/systemd/system`
and run from there. The tracked copy is already the template, holds no
secrets, and its only variable is a path. A `.example` twin would double the
files and gitignore something with nothing to hide.

What that leaves unguarded is drift in both directions, and both have
happened:

- A **repo** unit edited to a real path. Once as a half-edit, with
  `WorkingDirectory` pointing at the real path while `ExecStart` still said
  `youruser`. That installs without complaint and then fails.
- An **installed** unit still saying `/home/youruser`, because it was copied
  without substituting. It fails on first fire, and a timer that has never
  fired looks exactly like one with nothing to report.

`scripts/check-unit-paths.sh` catches both, plus any installed unit
referencing a path that does not exist. Read-only, exits non-zero on a
finding, so it works as a pre-commit hook or a manual pass:

```bash
scripts/check-unit-paths.sh
```

Media itself is intentionally not covered by either backup -- too
large, and not ephemeral container state. Every unit file under
`systemd/` uses `/home/youruser/...` as a placeholder. Replace it with
the real install path before copying units.

**A note on trusting a backup script:** a script that exits 0 isn't
proof it backed up everything -- this project's own history includes a
real case where a subtle tar-implementation quirk silently truncated a
backup run partway through the volume list with no visible error.
Actually run a restore periodically (an isolated scratch volume, not
the live one) rather than assuming success from a clean exit code.

### Recovering after a host reboot

`docker-stack.yml` (Swarm) reconciles itself automatically once the
daemon comes back. Standalone Compose containers can remain `Exited`
despite `restart: unless-stopped`. Dependencies such as qBittorrent's
`network_mode: service:vpn-client` can otherwise remain exited after a
host reboot. `systemd/mediastack-recovery.service` idempotently runs
`scripts/deploy.sh recovery` once Docker starts. Set
`COMMON_RECOVERY_COMPONENTS` to the standalone stacks this host runs:

```bash
sudo cp systemd/mediastack-recovery.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now mediastack-recovery.service
```

### Emergency access if the whole Docker stack is down

Two host-level (non-Docker) pieces exist specifically for the scenario
where Traefik/Authentik/the SSO gate itself is what's broken:

- **`systemd/ttyd.service`** -- a web terminal bound to the
  `docker_gwbridge` gateway IP (reachable from Traefik, not from the
  LAN/WAN directly), routed by a static Traefik entry so it's still
  reachable through the normal domain even if most of the stack is
  unhealthy. Gated by real PAM login (`ttyd ... login`), independent of
  Authentik.
- **`systemd/cloudflared-emergency.service`** -- a second, *independent*
  Cloudflare Tunnel (separate tunnel ID from the Docker one) that does
  nothing but forward raw SSH, gated by Cloudflare Access with
  short-lived certs instead of Authentik. Keeps working even if Docker
  itself won't start. `systemd/10-mediastack-hardening.conf` is the
  companion `sshd` drop-in -- key-only auth, plus trusting Access's
  short-lived certificate authority.

Neither depends on anything inside the Swarm stack. The organization-specific
Cloudflare SSH CA public key must be installed from your own Access tenant and
must not be committed as `cloudflared/access-ssh-ca.pub`.

## Organizarr -- one place for the settings that were painful to keep straight

A standalone open-source project -- [numbawon/organizarr](https://github.com/numbawon/organizarr),
image pulled from `ghcr.io/numbawon/organizarr` like everything else in
this stack -- that surfaces the handful of settings genuinely annoying
to keep consistent across the `*arr` apps by hand: authentication
method, download-client host/port, and Prowlarr's application/indexer
sync. It's not a clone of each app's full settings UI -- only the
fields actually worth centralizing.

Every app it manages is configured entirely through `<NAME>_URL` /
`<NAME>_CONFIG_PATH` env vars on the service below (see that project's
own README for the full reference) -- nothing about which apps exist is
hardcoded.

It talks to each app's real API (never a config file) using an API key
read from that app's own config directory under `.appdata`, mounted
read-only -- lazily, not
once at startup: on a fresh deploy, Swarm doesn't guarantee this
container starts after the apps it depends on, and each of those apps
only writes its own API key on its own first boot. A miss just gets
retried on the next request instead of caching a permanent failure, so
plain `docker stack deploy` is enough -- no manual ordering, no restart,
no one needing to notice and intervene.

If an app's key genuinely can't be auto-detected (its volume isn't
mounted, an unusual setup), every app's section has a manual-override
field as a fallback -- auto-detection still wins the moment it starts
working, the override is a safety net rather than a permanent pin.
Overrides persist in the `organizarr_data` volume (covered by both
backup scripts).

**This one is in the Admin tier** (see "Who can reach what" above),
using the same
"single-application provider, Admins group only" pattern already used
for Pi-hole/Portainer/Traefik's dashboard (see "Authentik first boot"
above), *not* the any-authenticated-user default the rest of the apps
get. Organizarr can rewrite authentication settings and download-client
credentials across the whole stack, so it deserves the tighter gate.

If you are standing this up yourself, that means creating a Proxy
Provider (forward auth, single application) with external host
`https://organizarr.<your-domain>`, an Application bound to it, a
policy binding for your Admins group, and adding the provider to the
embedded outpost. The Traefik side needs no special handling -- the
router keeps the ordinary `authentik@file` middleware, and the outpost
picks the most specific matching application by hostname.

## Monitoring & logs

### What bounds each log, and the two that had nothing

| Store | Ceiling | Enforced by |
|---|---|---|
| Loki | 720h / 30 days | its compactor, `retention_enabled: true` |
| Container stdout | 30 MB each (10 MB x 3) | Docker `json-file`, the `x-logging` anchor |
| Prometheus | 15 days | Prometheus default, no flag set |
| journald | ~10% of the filesystem | systemd default |
| suricata `eve.json` | 1 GB | `scripts/trim-runaway-logs.sh` |
| traefik `access.log` | 512 MB | the same script |

The last two had no ceiling at all. Both are written straight to a volume
by the app, and neither Traefik nor Suricata rotates its own. Both can grow
until they fill the disk unless the trim job enforces these ceilings.

Two things fix it, and both are needed.

**Stop writing what nobody reads.** Only two consumers touch `eve.json`:
CrowdSec parses `alert`, and suricata-exporter reads `stats`. Everything
else was written for no one -- DNS was 35.6% of the bytes and Pi-hole
already logs it, mdns 17.8% is LAN devices chattering, and `alert` was
0.05%. CrowdSec had read 730k lines from the file and parsed 306 of them.
The disables live in `docker-compose.ids.yml`; disabling a type does not
weaken detection, since rules still evaluate against every packet.

Two types **cannot** be disabled: `flow` and `quic` segfault Suricata
8.0.6 (verified with `suricata -T`, exit 139, each on its own). `flow` is
22.8% of the volume, which is why tuning alone cannot bound the file and
the script below exists. Re-test if the image is bumped.

**Then bound what is left.** `scripts/trim-runaway-logs.sh` truncates
either file past its ceiling and signals the writer to reopen its handle
-- SIGHUP for Suricata, SIGUSR1 for Traefik -- so a held descriptor
cannot leave a sparse file behind. It runs hourly via
`mediastack-trim-logs.timer` and is a no-op when both files are under
their limits.

It truncates rather than rotating and keeping. These logs are the
instrument you triage with, not a record: anything that mattered is in
Loki, and CrowdSec has already made its decisions from the alerts long
before a file gets this big. Keeping `eve.json.1` would double the disk
for data nobody reads.

### I2P, and the trackers that only exist inside it

Some torrent trackers have no clearnet address at all and can only be
reached from inside I2P; Postman (`tracker2.postman.i2p`) is the main one.
`docker-compose.i2p.yml` runs an `i2pd` router so those are reachable.

I2P is not a second VPN and not a proxy. It is an overlay network with no
clearnet exit: traffic between peers never leaves it, and a peer sees your
I2P destination rather than your IP. Torrenting is a first-class use, unlike
Tor, where it is forbidden and degrades the network for everyone else.

**It is deliberately NOT behind the VPN**, unlike qBittorrent. NordVPN has
no port forwarding, so a router behind it can never accept inbound tunnels,
and I2P allocates bandwidth toward peers that carry traffic for others. A
permanently firewalled router is slow for you and useless to the network.
I2P already provides the anonymity the VPN would duplicate; the VPN would
only hide from the ISP that you run I2P at all.

qBittorrent still reaches it, at `COMMON_LAN_IP:7656` rather than by
container name. Its resolver is gluetun's, which forwards to NordVPN
upstreams through the tunnel and cannot resolve Docker service names, so a
hostname there fails silently. Same reason the *arrs point at
`COMMON_LAN_IP:8888` for the HTTP proxy. gluetun's
`FIREWALL_OUTBOUND_SUBNETS` already allows the LAN, so the SAM connection is
permitted.

#### Using an I2P tracker

qBittorrent has native I2P support and is already configured for it:

| Setting | Value |
|---|---|
| `i2p_enabled` | true |
| `i2p_address` / `i2p_port` | `COMMON_LAN_IP` / 7656 (SAM bridge) |
| `i2p_mixed_mode` | **false** |

Then just add the torrent. A magnet or `.torrent` whose tracker is a `.i2p`
address routes over I2P automatically; qBittorrent opens a SAM session on
the first such torrent, not at startup, so an idle log is not a fault.
Nothing else changes: clearnet torrents keep using the VPN exactly as
before, and the two swarms are entirely separate sets of peers.

**Leave `i2p_mixed_mode` off.** On, it lets I2P torrents also connect to
clearnet peers, which defeats the entire point by exposing the VPN exit as
a participant in a swarm that is supposed to be I2P-only.

Set expectations: I2P is slow. Multi-hop tunnels in both directions, and
swarms are far smaller than clearnet. It is worth it for material that
exists nowhere else, not as a general replacement.

#### Finding the torrents: the HTTP proxy

SAM is only half of it. The tracker index pages are themselves `.i2p`
addresses and resolve nowhere else, so browsing needs i2pd's HTTP proxy,
published on the LAN at `COMMON_LAN_IP:4444`.

A SOCKS proxy is published alongside it on `COMMON_LAN_IP:4447`, same
`.i2p`-only behaviour, for clients that prefer SOCKS to HTTP.

Point a browser at the HTTP one and `http://tracker2.postman.i2p/` opens. In Firefox that is Settings -> Network Settings -> Manual proxy
configuration, HTTP Proxy `COMMON_LAN_IP` port 4444, with "Also use this
proxy for HTTPS" left OFF: I2P sites are plain HTTP inside the tunnel, and
i2pd will not CONNECT to clearnet hosts anyway.

It carries no credentials, unlike gluetun's proxy on 8888, and that is
deliberate rather than an oversight. With no outproxy configured, i2pd
serves `.i2p` destinations and refuses clearnet ones, so it is not an open
relay; gluetun's does exit to the internet and would be one without auth.
It is still bound to the LAN address rather than 0.0.0.0.

The full workflow, end to end:

1. Browse the tracker over the HTTP proxy, find a torrent, copy the magnet
   or download the `.torrent`.
2. Add it to qBittorrent exactly as any other torrent.
3. qBittorrent sees the `.i2p` announce URL and routes it over SAM by
   itself. It opens the SAM session on the first I2P torrent, not at
   startup, so an idle log before then is not a fault.

Nothing else changes. Clearnet torrents keep using the VPN, the two swarms
share no peers, and no per-torrent setting is needed.

#### The console, and why it is gated

The web console is at `i2p.<domain>` behind Authentik. That is not
optional: it can reconfigure the router, read its tunnels and shut it down,
and i2pd ships it with no authentication of its own. It is published to no
host port, so the Traefik route is the only way in.

i2pd also validates the `Host` header and answers `403 host mismatch` to
anything unexpected, which includes everything Traefik forwards. That is a
DNS-rebinding guard worth keeping, so the compose file names the hostname
with `--http.hostname` rather than disabling the check.

#### Why Prowlarr cannot drive the I2P tracker

Prowlarr ships two Postman definitions, both pointing at
`http://tracker2.postman.i2p/`, so the indexer exists. It still cannot be
used here, and the reason is worth recording because it looks like a
missing setting.

Prowlarr validates every indexer proxy by reaching a **clearnet** host
through it. i2pd refuses clearnet on both its HTTP and SOCKS proxies, since
no outproxy is configured. Measured:

```
socks5h -> tracker2.postman.i2p   302   works
socks5h -> example.com            000   refused
http    -> CONNECT example.com    000   refused
Prowlarr save, Http/Socks5/Socks4  400  "Unable to connect to proxy"
```

That refusal is the same property that makes these proxies safe to expose
on the LAN without credentials. The two requirements are directly opposed,
so no proxy type passes. The only way to satisfy Prowlarr is to give i2pd
an outproxy, which turns an unauthenticated LAN-exposed proxy into one that
can reach the whole internet. Not worth it for one tracker.

The working path is manual and already covered above: browse the tracker
over the HTTP proxy, add the torrent to qBittorrent, and it routes over SAM
on its own.

#### Two things that look broken and are not

- **`Network status: Firewalled`.** Port 12857 (TCP and UDP) is not
  forwarded to this host, so other routers cannot open tunnels inward. I2P
  works firewalled; it is just slower, and the router contributes less. Fix
  it by forwarding 12857 on the router to `COMMON_LAN_IP`.
- **A wall of `No profile yet` and `has not been created in 15 seconds`
  warnings on a fresh router.** Normal bootstrap. It takes tens of minutes
  to build a peer profile and a working tunnel pool. Judge it by tunnel
  creation success rate on the console, not by the log.

One genuine gotcha in the image: its entrypoint runs
`ln -s /i2pd_certificates $DATA_DIR/certificates` unconditionally on every
start, so every restart after the first logs a harmless
`ln: ... Permission denied`. Also do not pass `--ipv4=true` or
`--ipv6=false`; i2pd treats those as bare switches, exits with `option
'--ipv4' does not take any arguments`, and restart-loops the container.

### Verifying Suricata actually has rules

An IDS with zero rules looks exactly like a healthy one: the container is
up, the exporter answers, the dashboards render, and nothing alerts except
`SuricataNoRulesLoaded`. This has happened here once already, when the
ruleset lived in an anonymous volume and was lost on recreate. Do not judge
it by whether the container is running.

Ask the running engine over its unix socket. This is the only answer that
counts, because it reports what the live process loaded rather than what is
on disk:

```bash
docker exec suricata suricatasc -c ruleset-stats
# {"message":[{"id":0,"rules_loaded":47911,"rules_failed":0,...}],"return":"OK"}
```

Two things that look like faults and are not:

- **The rules file has far more lines than the rule count.** 68625 lines
  yielding 47911 rules is normal; the file carries comments and blanks.
- **`suricata -T` printing only a `local.rules` warning and exiting 1.**
  Test mode treats the missing-file pattern as fatal even though the engine
  starts fine and loads the full ruleset. Create the file once and the test
  becomes usable as a health check again:

  ```bash
  docker exec -u root suricata sh -c \
    'touch /var/lib/suricata/rules/local.rules && \
     chown suricata:suricata /var/lib/suricata/rules/local.rules'
  ```

  It lives in the `suricata_rules` named volume, so it survives recreates.
  Ownership matters: a root-owned file in that directory is the other way
  this has broken before, since Suricata drops to the `suricata` user and
  then cannot read its own ruleset.

### Reading the logs

Everything lands in Loki and is read through Grafana at
`grafana.<domain>` -> **Explore** -> Loki, or the
**Logs (what exists, and where to look)** dashboard, which exists so the
answer to "what have we got?" is not "remember the label names".

Query by `swarm_service` for anything in the Swarm stack, and by
`container` for the standalone ones (plex, pihole, sonarr, radarr, tdarr,
suricata, ollama), which have no `swarm_service` label at all.

```logql
{swarm_service="mediastack_traefik"}                  one service
{swarm_service=~"mediastack_.*"} |~ "(?i)error"       errors everywhere
{container="plex"}                                    a standalone container
{job="router", app="wlceventd"}                       wifi client events
{job="router"} |~ "(?i)(radar|dfs)"                   DFS radar evictions
```

Traefik's access log is JSON, so its fields can be filtered on directly
rather than by grepping text:

```logql
{swarm_service="mediastack_traefik"} | json | DownstreamStatus >= 400
{swarm_service="mediastack_traefik"} | json | ClientHost = "1.2.3.4"
```

The label set is the catalogue, and it is queryable without Grafana --
which matters when Grafana is the thing that is broken:

```bash
L=$(docker ps -qf name=mediastack_prometheus)   # any container with wget
docker exec $L wget -qO- 'http://loki:3100/loki/api/v1/labels'
docker exec $L wget -qO- 'http://loki:3100/loki/api/v1/label/swarm_service/values'
docker exec $L wget -qO- 'http://loki:3100/loki/api/v1/query_range?query={job="router"}&limit=50'
```

Retention is 720h (30 days), applied by the compactor -- see
`loki/loki-config.yaml`. Anything older is gone, so a question about last
month needs asking this month.

Loki is deliberately not backed up, locally or off-site. It holds nothing
but logs, and `loki-config.yaml` is in this repo, so a restored Loki
rebuilds itself and starts empty. Logs are the instrument you triage
with, not a record worth keeping: their value lives in the context that
produced them and expires with it. Restoring last month's access logs
tells you nothing useful about a host you have just rebuilt, and the
compactor was deleting the oldest of them anyway.

It can also become the largest item in an off-site backup. Oversized
snapshots pushing past a provider cap are
what silently broke that repo once before.

### Router logs are shipped, because the router cannot keep them

The router's log lives in tmpfs -- `/opt/var/log/messages` is a symlink
to `/tmp/syslog.log` -- so every reboot wipes it, including the boot
sequence needed to diagnose slow network recovery. It may not survive a
full day because drop-packet logging (`fw_log_x`) writes frequent
internet background scanning and pushes everything else out.

`promtail` therefore listens for syslog on **1514/tcp**, published
`mode: host` so the sender's address is not rewritten by the ingress
mesh, and the router ships to it. The receiving job is `router-syslog`
in `promtail/promtail-config.yml`; query it in Grafana as `{job="router"}`.

The router side is rendered from
`router/syslog-ng-remote.conf.template` using `COMMON_LAN_IP`. Run
`scripts/deploy.sh configured` or `scripts/render-config.py` after exporting
`.env`, then install the ignored generated file:

```bash
scp router/syslog-ng-remote.conf <router>:/opt/etc/syslog-ng.d/remote
ssh <router> '/opt/etc/init.d/S01syslog-ng restart'
```

Two things that are easy to get wrong:

**RFC5424, not the built-in setting.** The router's stock remote logging
(`nvram log_ipaddr`) emits BSD-format syslog (RFC3164), and promtail's
receiver parses only RFC5424. Shipping goes through scribe's syslog-ng,
whose `syslog()` driver emits RFC5424. A hand-written test frame missing
its structured-data field fails with `expecting a structured data
section ... [col 72]` -- the field is required and is `-` when empty.

**This does not replace the router's own log.** Messages produced while
the WAN is down can only arrive once it returns; syslog-ng queues them
in memory and flushes on reconnect, which covers a normal boot but not a
router that never comes back. Turning `fw_log_x` off is the complementary
fix: it stops the noise at source so the router's local log covers hours
rather than minutes.


Every service sets `TZ=${COMMON_TZ}` so logs read in local time rather
than a mix of local and UTC, which matters when correlating an incident
across Loki. Containers cannot drift from the host clock -- they share
the host kernel's clock and no time namespace is in use -- so the host's
NTP sync is the only thing that ever needs to be right, and `TZ` only
ever affects *display*. The one exception is Diun, whose watch schedule
is genuinely interpreted in the container's timezone -- `TZ` is not
cosmetic there.

A handful of images hardcode UTC in their own log output regardless of
`TZ` (Loki, cloudflared, Portainer, Navidrome). That is not worth
fighting: Loki in particular stores every ingested timestamp in UTC
internally by design, which is correct, and Grafana renders it back in
whatever timezone you are viewing from.


- **Prometheus** scrapes itself, `node-exporter` (host metrics),
  `cadvisor` (per-container metrics), and Traefik's own metrics
  endpoint -- see `prometheus/prometheus.yml`.
- **Grafana** is provisioned with Prometheus and Loki as datasources
  out of the box (`grafana/provisioning/`) and uses the header-trust
  pattern above instead of its own login.
- **Loki + Promtail** aggregate logs from every container, discovered
  through the socket proxy's existing `CONTAINERS` permission -- no raw
  socket mount, no host log-directory bind mount, just the same trust
  boundary as everything else. If you add services later, their logs
  show up automatically; nothing per-service to configure.
- **Alertmanager** routes what Prometheus fires; **alert-relay**
  (in-repo, `alert-relay/relay.py`) turns Alertmanager's fixed JSON
  webhook into a readable notification; **ntfy** pushes it to a phone.
  Alert rules live in `prometheus/rules/`. See "Alerting" below.
- **Diun** replaced Watchtower. See "Updates" below for why.

## The apps that are not forward-auth gated

Ten services deliberately carry no `authentik@file` middleware, for one
of two reasons: **a native client that cannot complete a browser login
redirect**, or **real OIDC of their own**, where the gate would only mean
logging in twice.

| service | why | what protects it instead |
|---|---|---|
| Plex | its own TV/mobile apps | Plex's own account system |
| Navidrome `/rest/*` | Subsonic API clients | per-person Subsonic password |
| Komga | has real OIDC, gate would be a second login; its client paths (`/api`, `/opds`, `/sse`, `/kobo`) also carry Mihon, Panels, Chunky and Kobo sync, which cannot follow a login redirect | native OIDC against Authentik, `Family` binding on the application, plus Komga's own per-user library restrictions and age ratings |
| ntfy | Android app holds a persistent connection | Cloudflare Access service token + ntfy tokens |
| Audiobookshelf | mobile app | native OIDC against Authentik |
| PinePods | mobile apps hold long-lived sessions | native OIDC against Authentik |
| Immich | mobile app | native OIDC against Authentik |
| Open WebUI | has real OIDC, gate would be a second login | native OIDC, `Admin`/`Contributor`/`Family` via groups claim |
| Cleanuparr | has real OIDC, gate would be a second login | native OIDC, `Admin` binding on the Authentik application |
| Home Assistant | mobile apps, webhooks, and integrations need its API directly | Home Assistant accounts, MFA, and long-lived access tokens |

Putting the forward-auth gate in front of any of them does not "add
security", it breaks the app: every API call gets bounced to a login
page the client cannot render. **Do not add `authentik@file` to these
routers for consistency.**

Komga is pattern 3 (real OIDC), configured in `.appdata/komga/application.yml`, which is git-ignored because it holds the client secret. Two things about it are worth knowing. Komga matches an incoming identity to an existing account **by email**, so an Authentik user whose address matches an existing Komga user lands on that account and keeps its roles; anyone else gets a fresh, non-admin account because `oauth2-account-creation` is on. And Komga has **no group-to-role mapping at all**: adding a `groups` scope achieves nothing. Who may log in is decided solely by the Authentik application's group binding; what they can see is decided inside Komga.

**Komga's `/api/v1/claim` is the exception inside the exception.** On a
Komga with no users yet, that path takes an unauthenticated POST and makes
the caller the administrator. Ungated and public, it hands the server to
whoever finds the hostname first, and it reopens every time the database
is reset or restored empty, which is exactly when nobody is watching. It
therefore has a third router of its own that *is* gated, at
`priority=1000`.

That number is not arbitrary and must not be "tidied" down. Traefik's
default router priority is **the rule's length in characters**, and the
ungated `komga-api` rule runs to about 118 of them. A value that looks
decisively large, such as 100, is silently smaller and loses: claim
requests go back to the ungated router, nothing appears in the logs, and
the only symptom is that `/api/v1/claim` answers `200` instead of
redirecting. Check it with:

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://komga.<domain>/api/v1/claim   # want 302
curl -s -o /dev/null -w '%{http_code}\n' https://komga.<domain>/opds/v1.2/catalog  # want 401
```

A `302` on the first means Authentik is holding the claim path. A `401` on
the second means Komga's own auth is carrying the client paths, which is
the whole premise of leaving them ungated.

Audiobookshelf and Immich are pattern 3 (real OIDC), not pattern 1. The
Authentik side is already created (`Audiobookshelf OIDC`, `Immich OIDC`
providers plus their applications); the app side is configured in each
app's own UI after first boot, because neither accepts OIDC settings as
environment variables:

- **Cleanuparr**: Settings -> Authentication -> OIDC. One field is a
  trap: its "redirect url" wants the app's BASE url
  (`https://cleanuparr.<domain>`), not a callback path. Cleanuparr
  appends `/api/auth/oidc/callback` itself, so pasting the full callback
  produces `.../oidc/callback/api/auth/oidc/callback` and fails as a
  redirect_uri mismatch with nothing in the logs explaining why. The way
  to see what it actually sends is to POST to `/api/auth/oidc/start`,
  which returns the authorization URL it built.

  After enabling OIDC it asks you to *link* the account. That is not
  access control, Authentik's group binding already handles that; it
  ties the OIDC identity to the existing local account so they are one
  user. Do it before turning on `oidcExclusiveMode`.

  `oidcExclusiveMode` is **on** here, which means the local password path
  is gone. Cleanuparr is now reachable only while Authentik can complete
  an authorization, so an Authentik outage or the linked identity losing
  its `Admin` binding locks the app entirely. That is the intended trade
  (one identity, no second credential to leak), but it means recovery is
  a host-level job: stop the container and clear the flag in
  `cleanuparr_config`'s SQLite, or fix Authentik. There is no in-app back
  door, by design.

  Organizarr reads this state from `/api/auth/status` and shows it on the
  Cleanuparr card, so "OIDC, exclusive" is visible without opening the app.

- **Audiobookshelf**: Settings -> Authentication -> enable OpenID
  Connect. Paste the issuer URL and click Auto-populate, then fill in
  the client ID and secret. In Authentik, enable both
  `authorization_code` and `refresh_token` grant types on the provider;
  leaving only `refresh_token` lets authentication finish but returns
  `invalid_request` at Audiobookshelf's callback. Replace Authentik's
  default `email` scope (which returns `email_verified: false`) with a
  provider-specific mapping that returns the managed family account's
  email and `email_verified: true`; Audiobookshelf rejects unverified
  email while matching or auto-registering users. Add the mobile redirect
  URI under *Allowed Mobile Redirect URIs*.
- **Immich**: Administration -> Settings -> OAuth Authentication.

Client IDs and secrets are in `secrets/oidc-clients.env` (git-ignored).
Issuer URL for both:
`https://auth.<domain>/application/o/<app-slug>/.well-known/openid-configuration`

## Recyclarr

Recyclarr is the complement to Organizarr: Organizarr centralizes auth
and download-client settings, Recyclarr owns quality profiles and custom
formats from the TRaSH Guides.

Three things about it are easy to get wrong, all of which cost time here:

- **There is no `:latest` tag.** Only major-version tags. `:latest` gets
  `manifest unknown` and Swarm rejects the task in a loop.
- **It must be version 8, not 7.** The official config templates track
  the v8 schema and use `quality_profiles: - trash_id:`, which v7 cannot
  parse; on 7 the sync dies with a bare `Exception at line 30`.
- **The templates are complete configs, not includes.** There is no
  `includes` directory in the template repo, so
  `include: - template: <name>` never resolves and fails with "unable to
  find config include with name". `recyclarr/configs/*.yml` are copies of
  the official templates with `base_url` and `api_key` filled in, which
  is exactly what `recyclarr config create --template` would produce.

`reset_unmatched_scores` is turned **off**, against the template default.
The template ships it as `true`, which zeroes the score of every custom
format the guide does not explicitly set, including anything tuned by
hand. A daily cron should not quietly undo manual work.

The first sync created new profiles rather than modifying existing ones
(37 custom formats and a `WEB-1080p` profile in Sonarr, 40 and
`HD Bluray + WEB` in Radarr), so pre-existing profiles were untouched.

## DNS

Four moving parts, three of which live outside this repo. Written down
because a silent change to any of them breaks something that looks
unrelated.

```
LAN device ---> asks the router (DHCP tells it to)
                  |
                  +-- DNS Director DNATs :53 to Pi-hole
                          |
this server ------------> Pi-hole (blocklists)         [127.0.0.1]
                          |
                          +-- forwards to the router   [MAC-exempt, no loop]
                                  |
                                  +-- stubby -> DNS-over-TLS -> Cloudflare
```

**Router (nvram, not in this repo).** `dnsfilter_enable_x=1`,
`dnsfilter_mode=8` ("User Defined 1"), `dnsfilter_custom1` = Pi-hole.
`dnspriv_enable=1` with `dnspriv_profile=1` (opportunistic) and
Cloudflare's IPv4 DoT servers. IPv6 upstreams are deliberately omitted:
this host has no IPv6 route and they fail with "Network unreachable".

**The MAC exemption is load-bearing.** DNS Director's client list holds
this server's MAC set to "No Redirection", solely so Pi-hole's own
upstream queries can reach the router instead of being DNAT'd back to
Pi-hole. Remove it and DNS dies house-wide immediately.

**The DHCP lease says the ROUTER, and that is correct.** Asuswrt
suppresses DHCP option 6 whenever DNS Director is enabled, so
`dhcp_dns1_x` is stored but never emitted. Clients are told to use the
router and then silently redirected. A lease showing the router's address
is not a symptom of anything.

**This server needs its own resolver pinned.** It is MAC-exempt, so
without intervention its own browsing skips Pi-hole entirely -- encrypted
by DoT, but unfiltered. NetworkManager is set to
`ipv4.dns "127.0.0.1 <router>"` with `ipv4.ignore-auto-dns yes`. Pi-hole
runs with `network_mode: host`, so loopback reaches it directly. Without
`ignore-auto-dns`, a DHCP renewal silently reverts this and the desktop
stops being filtered.

**Pi-hole settings are NOT locked via FTLCONF_ env vars**, apart from
`misc_dnsmasq_lines`. Anything set that way becomes read-only in the web
UI, which is a worse trade than declaring it here. The consequence is
that `dns.listeningMode` and `dns.upstreams` live only in the
`pihole_config` volume; both backup scripts cover it.

`filter-AAAA` is deliberate policy, not a leftover workaround. It was
originally added because the router SERVFAILed every AAAA query and
musl-based containers fail the entire lookup when either half fails. The
router has since been fixed, so that reason is gone -- but a second,
better reason replaced it.

**This network has no IPv6 at all.** Not "IPv6 is disabled": there is no
prefix and no route, end to end.

```
host: 0 global v6 addresses, 0 default v6 routes, curl -6 -> HTTP 000
router: ipv6_service=ipv6pt (passthrough), ipv6_prefix empty,
        ipv6_wan_addr empty, ping6 -> Network is unreachable
```

Handing out AAAA records on a v4-only network means clients try IPv6
first (RFC 6724 / Happy Eyeballs), fail to connect, and fall back.
Browsers absorb that in roughly 250ms. Plain-socket clients without Happy
Eyeballs -- the *arr apps, qBittorrent -- can stall on a full connect
timeout first. Suppressing AAAA is the correct configuration here, and
removing it would trade a cosmetic oddity for real latency.

The only visible artifact is that a blocked domain returns `::` for AAAA
instead of `0.0.0.0`. Both mean blocked.

If IPv6 is ever enabled, the order matters: switch the router off
passthrough, confirm the ISP actually delegates a prefix, verify gluetun
blocks IPv6 egress (`FIREWALL_OUTBOUND_SUBNETS` is IPv4-only, so the
*arr apps sharing its namespace could leak around the VPN), and only
then remove this.

### Blocklists

Three lists, deliberately few. Gravity holds ~2.4M domains.

| list | what for |
|---|---|
| Hagezi Multi PRO | the main blocklist; aggregates 200+ upstream sources |
| Hagezi Threat Intelligence Feeds | malware, phishing, scam domains |
| StevenBlack unified | belt and braces; heavy overlap with the above, harmless |

Two lists were removed. One pointed at a GitHub *web page* rather than a
raw file, so gravity imported SVG path data as domain names (entries like
`1.078-3.144-.292-.741`). The other was `StevenBlack/data/StevenBlack/hosts`,
94% of which is already in the unified list.

**The allowlist is empty on purpose.** Rather than importing a general
anti-breakage list, the domains this stack actually depends on were tested
against gravity directly: TMDB, TVDB, MusicBrainz, Plex, the container
registries, B2, Cloudflare, ntfy, the TRaSH guides and the rest. Zero false
positives. The only blocked results were `sentry.io` and
`notify.bugsnag.com`, which are telemetry and should stay blocked.

`anudeepND/whitelist` is the commonly-recommended Pi-hole allowlist and is
deliberately NOT used: its last commit was March 2024. Adding a stale
dependency to fix a problem that does not exist is how the Watchtower
situation happened.

Re-run that check after changing lists:

```
docker run --rm --network host alpine sh -c 'apk add -q bind-tools
for d in api.themoviedb.org api.thetvdb.com plex.tv musicbrainz.org \
         ghcr.io registry-1.docker.io api.backblazeb2.com; do
  printf "%-26s %s\n" "$d" "$(dig +short @<pihole> -t A $d | head -1)"
done'
```

An empty result or `0.0.0.0` means blocked. Note `filter-AAAA` makes
blocked domains return `::` for AAAA rather than `0.0.0.0`; both mean
blocked.

### Browser DNS-over-HTTPS

A browser doing its own DoH bypasses every layer above -- Pi-hole never
sees the query, so no blocklists, no query log, no per-client visibility.

Handled at the network level, not per-device: Pi-hole answers NXDOMAIN
for `use-application-dns.net` via `misc.dnsmasq_lines`. That is Mozilla's
documented opt-out signal. Firefox checks it on startup and disables DoH
on its own, which covers every Firefox on the LAN -- phones and laptops
included -- without touching anyone's browser settings.

It is a soft signal by design. Anyone can still tick "Enable DNS over
HTTPS" in Settings and override it, and that is intentional: an
enterprise policy file could enforce it, but locking a browser setting on
a machine someone actually uses is a worse trade than the marginal
coverage it buys.

Chrome is not installed. If it is ever added, it only auto-upgrades to
DoH when the system resolver is a recognised DoH provider, which Pi-hole
is not, so its default is already safe.

### What watches this

`blackbox-dns` checks that resolvers answer. `blackbox-dns-blocked`
checks that Pi-hole still *filters*, by querying a known-blocked domain
and requiring `0.0.0.0` -- the first passes just as happily when Pi-hole
has been bypassed and something upstream is answering in its place.
Verified in both directions: the probe returns `probe_success 0` against
the router and `1` against Pi-hole, with both returning an answer, so it
is inspecting content rather than reachability.

Not covered: this server's own `resolv.conf` regressing. That is a
NetworkManager setting no probe here can see.

### Why the databases get dumped as well

Their data directories are already backed up, by tarring them while
Postgres is running. Every backup prints proof of the problem:

```
tar: ./base/16384/23654: file changed as we read it
```

That is Postgres writing while tar reads. Because the whole `PGDATA`
including `pg_wal` is captured, restoring one behaves like recovery from an
unclean shutdown, which Postgres normally handles. Normally is carrying a
lot of weight there: a file torn mid-write can leave a cluster that will not
start, and you would find out at restore time, which is the worst moment to
find out anything.

A logical dump has no such failure mode. It runs against a consistent
snapshot and restores into any compatible server rather than needing a
byte-identical one. Both are kept: the tarball is faster and preserves
everything, the dump is the copy that is coherent by construction.

It also closes a gap the restore test cannot reach. `verify-backups.sh`
proves a *file tree* comes back, currently Prowlarr's config. Nothing was
proving a database could.

**`pg_dump` runs inside each container**, so its version always matches the
server. This stack runs Postgres 16 (Authentik), 18 (PinePods) and 14
(Immich) at once, and a single host-side `pg_dump` would fail against the
newer two.

**Each dump is verified, not assumed.** Valid gzip, and at least one
`CREATE TABLE`. A dump that is valid gzip and contains no schema is the
failure worth catching: it looks like a file and restores to nothing. A
dump that fails verification is deleted rather than left looking like a
backup.

**Roles are dumped too** (`pg_dumpall --globals-only`, the
`*-globals.sql.gz` files). Roles live outside any one database, so a
table-only restore gives you tables that nothing has permission to read.

**A failed dump is loud but not fatal.** Losing the whole backup because
one database was unreachable is the wrong trade, so both jobs warn and
continue, and the off-site job still ships whatever dumps did succeed
rather than dropping all three.

To restore one:

```bash
gzip -dc authentik.sql.gz | docker exec -i <postgres-container> \
  psql -U authentik -d authentik
```

The dumps use `--clean --if-exists`, so they replay into a non-empty
database without hand-editing. Restore the matching `*-globals.sql.gz`
first if the roles are missing too.

## Backup verification

`scripts/backup-offsite.sh` exiting 0 proves an upload happened. It does
not prove the data comes back. `scripts/verify-backups.sh`, on a weekly
timer, is what actually checks:

- **Integrity, every run.** `restic check --read-data-subset=5%` walks
  the repository structure *and* downloads and hashes a random 5% of the
  real pack files. Structure-only checking would miss silent corruption
  in B2, which is the failure this exists to catch.
- **File restore, every 28 days.** Restores one path out of the newest
  snapshot into a scratch directory and asserts the restored file count
  equals what the snapshot manifest lists. `RESTORE_PATH` selects it, and
  it is a full snapshot path rather than a volume name: once configs moved
  into `.appdata` the two stopped having a mechanical relationship, and
  the old `/data/${RESTORE_VOLUME}` form silently pointed at a path that
  no longer existed.
- **Database restore, every 28 days.** Restores a `pg_dump` out of the
  newest snapshot, loads it into a disposable `postgres:16` container with
  no volume, and asserts the resulting table count matches what the dump
  itself declares. Authentik's by default, because losing that database
  locks you out of every service behind SSO. This is a different failure
  from the file restore above: a dump can be present, correctly sized and
  valid gzip while being unloadable, and the only way to find out is to
  load it. `DB_RESTORE_DUMP` and `DB_RESTORE_IMAGE` override the target;
  the image tag has to match the server the dump came from, since a dump
  from 16 will not load into 14.

Those two are the only steps that prove recovery rather than proving the
bytes hash correctly, and they prove different things: one that a
directory comes back, the other that a database does.

Results are written as Prometheus metrics into the
`node_exporter_textfile` volume and served by node-exporter's textfile
collector, which is how a job that runs once a week becomes something
Prometheus can alert on continuously. `BackupVerificationStale` fires if
the timer itself stops, because "no failures reported" and "nothing is
checking" otherwise look identical.

Four details worth not re-learning:

- `restic ls` needs **`--recursive`**, or it lists only the top level
  (10 entries against 555 actual files) and the assertion fails every
  run. Use `--json` and count `"type":"file"` so directories are not
  counted against a `find -type f` total.
- restic runs as root inside its container, so the restored tree is
  root-owned and the script cannot delete it as an ordinary user.
  Cleanup runs in a throwaway container for that reason.
- Count tables across **every non-system schema**, not just `public`.
  Authentik keeps 230 tables in `public` and another 155 in a `template`
  schema. The dump's `CREATE TABLE` lines span both, so counting only
  `public` compared 230 against 385 and failed a restore that had worked
  perfectly. Both sides have to be counted the same way.
- The dumps carry `--clean --if-exists`, so their `DROP` statements fail
  harmlessly against a fresh database. `ON_ERROR_STOP` is deliberately
  off and the table count is the assertion, not `psql`'s exit status.

`secrets/` is included in the off-site backup and deliberately not in the
local one. It is git-ignored by design, which also means it exists in
exactly one place, and it holds the WireGuard key, the Plex claim token
and the ntfy credentials. restic encrypts before anything leaves the
host; the local job would only write a second plaintext copy to the same
disk.

## Updates

Updates come in three layers. **Diun** detects newer images, the weekly
**night shift** applies most of them with a safety net, and a short list of
sensitive services is updated by hand after you read the release notes.

### The night shift

A systemd timer runs `scripts/night-shift.sh` every Wednesday at 04:30, after
the 02:00 backup. It runs `scripts/roll-unpinned.sh --unattended` with a look
at `scripts/status.sh` before and after, so a problem the update caused shows
up as new even when older ones are still open.

- **Swarm services** are watched for 45 seconds after each new task starts and
  roll themselves back if it does not stay up.
- **Standalone containers** (the download stack, Plex and the like) must come up
  healthy within three minutes, or the previous image is put back.
- **You hear only when something changed.** One ntfy note lists what was
  updated. A high-priority note says if anything rolled back, failed or is newly
  broken. A quiet week sends nothing.

Install the timer once with `./scripts/install-units.sh night-shift`, then
confirm it with `systemctl list-timers | grep night`. Run it yourself, or just
see what it would do, with:

```
./scripts/night-shift.sh -WhatIf    # report only, change nothing
./scripts/night-shift.sh            # what the timer runs
```

Logs: `journalctl -u mediastack-night-shift`.

### Updated by hand

These are never touched by the night shift, because a bad update takes more
down than one app, or migrates data:

- **Traefik, Authentik and traefik-manager.** Read the release notes first.
  Traefik is the front door, Authentik is the login, and traefik-manager can
  rewrite Traefik's own auth.
- **The databases and caches:** Postgres and Redis, plus the Immich, PinePods
  and Mattermost databases and the AudioMuse database.
- **PinePods**, whose image is built locally by `deploy.sh stack` and never
  pulled from a registry.
- **Syncthing**, pinned to the 2 series because a major version migrates its
  database.
- **Pi-hole**, skipped on unattended runs because it is DNS for the whole house
  and both worker nodes.

When one of these has a newer image waiting for more than eight days, the
`ImageUpdateAvailable` alert tells you, so a hand-updated service cannot be
forgotten.

### Diun

Diun checks registries daily and records what it finds. It has a **Swarm
provider** that reads services directly, plus a Docker provider for the
standalone containers. It has no write access and cannot restart anything.

Findings surface as the Prometheus metric
`diun_image_update_available{provider,image}`, which
`prometheus/rules/alerts.yml` turns into a notification through the same path
as every other alert. One alert pipeline, one place to silence.

Diun watches *registries*, not GitHub releases. That is the more reliable
signal here: several of these projects tag releases inconsistently, but all of
them have to push an image.

### Why it is not Watchtower

Watchtower was used before, and the reason it was replaced is worth writing
down because the old setup looked correct and was not:

- **Watchtower operates on containers, Swarm reconciles from service
  specs.** Every service in `docker-stack.yml` is digest-pinned in its
  spec (`docker service inspect` shows `traefik:v3.7@sha256:...`, and
  that includes the ones on `:latest`). If Watchtower had stopped a
  container to update it, Swarm would have recreated the task from the
  unchanged spec. The net effect was a restart, not an update.
- **The opt-out labels never applied.** They were written under
  `deploy.labels`, which are *service* labels. Watchtower reads
  *container* labels, and the task containers carried only
  `com.docker.stack.namespace`. So the `enable=false` on Traefik,
  Authentik, Postgres, Redis and the socket proxy protected nothing.
- It genuinely worked for the standalone containers in
  `docker-compose.download.yml` and `docker-compose.plex.yml`, which are real
  containers rather than Swarm tasks.

The night shift updates Swarm services by changing the service spec, which is
the only update Swarm honors. It passes `image:tag@digest` so the new digest
stays recorded and the next run can compare against it.

### Pitfalls

- Never run a plain `./scripts/deploy.sh stack` just to change one service. It
  rebuilds the PinePods image from source, which takes ten minutes or more with
  a cold build cache.
- `docker service update` can exit 0 after a rollback. The scripts check the
  update status, so check it too if you update by hand.
- After any Traefik restart, force-restart cloudflared:
  `docker service update --force mediastack_cloudflared`.

## Multi-node placement and checks

Bind mounts and named volumes are both local to one node, so a service that
mounts anything must never be schedulable on a node that lacks its data. Every
such service in `docker-stack.yml` carries `node.labels.role == core`
(`bootstrap.sh` labels the first node; add the label to any other node that
should hold state). `scripts/swarm-preflight.sh` fails when a service with
volumes is unpinned or when no node carries the label, and `deploy.sh stack`
runs it first.

`scripts/ci-validate.sh` runs the checks that need no live stack: the
placement preflight, `.env.example` against `validate-env.py`, `docker stack
config` and every compose file rendering, and shellcheck. The `Validate`
workflow runs it on every push.

New Authentik forward-auth apps: `scripts/authentik-proxy-app.sh <slug> <host>
<group[,group]>`. Providers made by hand in `ak shell` lack redirect URIs,
scope mappings and grant types, which shows up as "Redirect URI Error"; the
script sets all three and is safe to re-run on an existing app.

## Alerting

```
Prometheus (rules/) --> Alertmanager --> alert-relay --> ntfy --> phone
                                              ^
                             Diun metrics ----+ (scraped by Prometheus)
```

- **Rules** are in `prometheus/rules/alerts.yml`, kept deliberately
  small. A noisy alerting system gets muted, and a muted one is worse
  than none because you believe you have one.

### Every alert, and what it means

Alert rules across the files in `prometheus/rules/`. Until now the README
named three of them, so an alert arriving on your phone at 3 a.m. sent you
grepping the rules files to find out what it meant. Each rule still carries
its full reasoning as a comment beside it; this is the index.

Regenerate after adding a rule rather than editing by hand:

```bash
grep -hE "^      - alert:|severity:|summary:" prometheus/rules/*.yml
```

| Alert | Severity | Fires when |
|---|---|---|
| **Backups** | | |
| `BackupDatabaseRestoreFailed` | critical | Database restore test failed |
| `BackupIntegrityFailed` | critical | restic check failed on the off-site repository |
| `BackupJobFailed` | critical | The off-site backup job failed on its last run |
| `BackupJobStale` | critical | No successful off-site backup in over 30 hours |
| `BackupRestoreTestFailed` | critical | Backup restore test failed |
| `BackupRestoreTestStale` | warning | No successful restore test in over 45 days |
| `BackupSnapshotsMissing` | critical | Off-site repository has fewer than 2 snapshots |
| `BackupVerificationStale` | warning | Backup verification has not run in over 9 days |
| **Indexers** | | |
| `IndexerFailureRateHigh` | warning | <label> failing <label> of queries |
| `ProwlarrMetricsWindowTruncated` | warning | Indexer metrics cover less than the full window |
| **Routers** | | |
| `RouterUnreachable` | warning | Router not answering: <label> |
| `RouterTemperatureHigh` | critical | <label> <label> at <label>C |
| `RouterMemoryLow` | warning | <label> has under 10% memory free |
| `RouterBackhaulWeak` | warning | Weak mesh backhaul: <label> at <label> dBm |
| `RouterConntrackFilling` | warning | <label> connection table over 80% full |
| `RouterExporterStale` | warning | Router metrics have not updated in 15 minutes |
| `RouterNtpServerSuspicious` | critical | Router <ip> has a non-hostname NTP server setting |
| `RouterSshKeysChanged` | critical | SSH keys changed on router <ip> |
| `RouterTelnetRunning` | critical | A telnet daemon is running on router <ip> |
| **Accounts** | | |
| `AuthentikNewAccount` | info | New Authentik account: <label> |
| `AuthentikWatchdogStale` | warning | Authentik account watch has not run in over an hour |
| **Media library** | | |
| `MediaRootOwnedFiles` | warning | Root-owned files under <label> |
| `MediaStorageCritical` | critical | Media storage below configured critical threshold |
| `MediaStorageFilling` | warning | Media storage below configured warning threshold |
| `MediaWatchdogFailed` | warning | Media watchdog could not complete its checks |
| `MediaWatchdogStale` | warning | Media watchdog has not run in over 14 hours |
| `PodcastEpisodesMissingDuration` | info | Episodes with no duration: <label> |
| `PodcastImportWillFail` | info | COMM frames will fail the next import: <label> |
| `PodcastImportedEmpty` | warning | Podcast has zero episodes: <label> |
| `PodcastNotImported` | warning | Podcast folder is not in PinePods: <label> |
| `PodcastOrphanEpisodes` | warning | Episodes point at missing files: <label> |
| `PodcastTitleDrift` | info | Stored titles no longer match file tags: <label> |
| **Reachability and TLS** | | |
| `OriginTlsCertExpiringSoon` | critical | Traefik's Let's Encrypt certificate expires in under 21 days |
| `OriginTlsProbeDown` | warning | Cannot reach Traefik directly to check its certificate |
| `PublicEndpointDown` | critical | <label> is unreachable from outside |
| `TlsCertExpiringSoon` | warning | TLS certificate for <label> expires in under 14 days |
| `TunnelDown` | critical | Multiple public endpoints down: tunnel or DNS, not the apps |
| `HomeServiceDown` | warning | Optional Home Assistant or Scrutiny service is unavailable internally |
| **DNS** | | |
| `DnsFilteringBypassed` | warning | Pi-hole is answering but no longer blocking |
| `DnsResolverAaaaFailing` | warning | AAAA lookups failing on the <label> resolver |
| `DnsResolverDown` | critical | DNS resolver <label> not answering |
| **Host and containers** | | |
| `BtrfsDeviceErrors` | critical | btrfs <label> errors on <label> |
| `ContainerRestartLoop` | warning | <label> is restarting repeatedly |
| `SwarmServiceNoContainers` | critical | <service> has no running container |
| `HostMemoryPressure` | warning | Less than 10 percent memory available |
| `PrometheusNotConnectedToAlertmanager` | critical | Prometheus cannot reach Alertmanager |
| `SystemDiskCritical` | critical | System disk below configured critical threshold |
| `SystemDiskFilling` | warning | System disk below configured warning threshold |
| `TargetDown` | critical | <label> has been unreachable for 5 minutes |
| `Watchdog` | none | Alerting pipeline is alive |
| **Intrusion detection** | | |
| `CrowdSecDown` | critical | CrowdSec is unreachable |
| `SuricataDroppingPackets` | warning | Suricata dropping <label> of packets |
| `SuricataExporterDown` | critical | Suricata exporter is unreachable |
| `SuricataNoRulesLoaded` | critical | Suricata has ZERO detection rules loaded |
| `SuricataNotCapturing` | critical | Suricata is capturing no packets |
| `SuricataRulesFailed` | warning | <label> Suricata rules failed to load |
| `SuricataStale` | critical | Suricata is not emitting stats |
| `AntivirusEngineDown` | critical | ClamAV is unavailable |
| `AntivirusExporterDown` | critical | Antivirus scanner is unreachable |
| `AntivirusFileScanErrors` | warning | Files could not be scanned |
| `AntivirusOversizeFiles` | warning | Files exceed the automatic scan limit |
| `AntivirusScanStale` | critical | Antivirus inventory scan is stale |
| `AntivirusThreatDetected` | critical | Malware was detected in a scanned file |
| **Image updates** | | |
| `DiunStale` | warning | Diun has not completed a run in over 26 hours |
| `DiunTrackingNothing` | warning | Diun completed a run but is tracking no images |
| `ImageUpdateAvailable` | info | Update waiting over 8 days: <label> (the night shift has not applied it; update it by hand) |
| `TdarrTranscodeErrors` | warning | Tdarr has failed jobs (originals left untouched) |
| `TdarrNoWorkers` | info | Tdarr libraries are enabled but the node has no transcode workers |
| `TdarrApiUnreachable` | warning | The conversions exporter cannot read Tdarr's API |
| `ConversionsMetricsStale` | warning | Conversion metrics are over 10 minutes old |
| `GpuHot` | warning | GPU above 83°C for 15 minutes |
- **Editing a rule is not enough to apply it.** The rules directory is a
  bind mount, so the new file is inside the container immediately, but
  Prometheus only re-reads it on SIGHUP. `docker stack deploy` will not
  do it either: if nothing in the service spec changed, Swarm leaves the
  running task alone and the old rules keep evaluating against the old
  thresholds, with no warning anywhere that the file on disk and the
  rules in memory have diverged. After editing:

  ```bash
  docker run --rm -v "$PWD/prometheus:/p" --entrypoint promtool \
    prom/prometheus:latest check rules /p/rules/alerts.yml
  docker kill -s HUP "$(docker ps -qf name=mediastack_prometheus)"
  ```

  Then confirm what is actually loaded, not what is on disk:
  `wget -qO- http://localhost:9090/api/v1/rules` from inside the
  container. The HTTP `/-/reload` endpoint returns 403 here, because
  `--web.enable-lifecycle` is deliberately not set: it would let anything
  that can reach port 9090 on the `edge` overlay reload or shut down
  Prometheus, and SIGHUP already does the job from the host.
- **`Watchdog`** always fires and is routed to a dead-end receiver, so
  it never notifies. Its job is to be *visible in Alertmanager's UI*.
  If you look and it is missing, the alert pipeline itself is broken --
  which is otherwise indistinguishable from "nothing is wrong".
- **`alert-relay`** is in this repo rather than an off-the-shelf bridge.
  There are five competing community Alertmanager-to-ntfy bridges, none
  official, and the best-maintained had not shipped in over a year. A
  dead relay fails *silently*, which is the worst possible failure mode
  for the thing that tells you about failures. It is stdlib-only Python
  on a stock `python:3-alpine`, so there is no image to build and
  nothing to rot.
- **Severity drives priority.** `critical` publishes at ntfy priority 5,
  which bypasses Android Do Not Disturb and is allowed to wake you.
  `warning` is 4, `info` is 3. Keep that distinction meaningful.

### ntfy is deliberately not behind Authentik

ntfy is the one internet-reachable service with no forward-auth gate.
The Android app holds a persistent connection and cannot complete a
browser login redirect, exactly like Plex and Navidrome's `/rest/*`
path. Putting `authentik@file` on its router breaks push delivery
entirely. **Do not "fix" this for consistency.**

What protects it instead, in layers:

1. **Cloudflare Access** with a service token at the edge, so
   unauthenticated requests never reach the ntfy process at all. The
   Android app sends `CF-Access-Client-Id` / `CF-Access-Client-Secret`
   via *Settings -> Advanced -> Custom headers*.
2. **`auth-default-access: deny-all`** in `ntfy/server.yml`, so anything
   that got past Cloudflare still needs a valid ntfy token.
3. **No published port.** Ingress is the Cloudflare Tunnel like
   everything else; there is no exposed origin IP.

Accounts are least-privilege: `relay` is write-only on the topic,
`phone` is read-only, neither is an admin. Run `scripts/init-ntfy.sh`
after the first deploy to create them and issue the tokens.

If an iPhone ever needs to subscribe, note that self-hosted ntfy must
set `upstream-base-url` to forward `poll_request` messages through
ntfy.sh for APNs. Message *content* stays on your server, but a ping per
alert transits a third party, and Cloudflare Access likely breaks the
iOS notification-service-extension fetch.

## Media library watchdog

Every media failure this stack has actually hit was silent. Not "logged at
debug", silent: the container was up, the mounts were fine, and nothing
anywhere said the library was wrong.

- A PinePods import that returns `500` and lands **zero** episodes, showing
  in the UI as a podcast that simply has nothing in it.
- `.m4a` episodes imported with durations of `0` and no artwork,
  because PinePods reads neither from MP4-container files.
- Episode titles left stale after their files were retagged,
  because an import only ever inserts *new* episodes and will never correct
  a row that already exists.
- Root-owned files under `Audiobooks`, from Audiobookshelf running as
  uid 0, found only because something else failed to write there.

`scripts/media-watchdog.py` runs every 6 hours and compares what is on disk
against what the indexing apps believe, writing `mediastack_media_*` metrics
into the node-exporter textfile volume. Same mechanism as
`scripts/verify-backups.sh`: a job on a timer becomes something Prometheus
can alert on continuously. The **Media library watchdog** dashboard
(uid `media-watchdog`) shows the current state and the per-podcast detail.

What it checks, each one a failure listed above:

| Check | Catches |
|---|---|
| folder on disk with no PinePods entry | a failed import, files present but nothing playable |
| podcast row with zero episodes | the COMM/NUL import failure specifically |
| episodes with duration 0 | MP4-container shows importing half-blind |
| every episode missing artwork | the same MP4 blind spot |
| stored title vs the file's tag | retagging that never reached the database |
| rows pointing at a missing file | media deleted without removing the row |
| files carrying an ID3 COMM frame | an import that *will* fail, before you run it |
| root-owned paths under a media tree | an app running as uid 0 |

The COMM check is the odd one out: it is the only one that fires about
something that has not gone wrong yet. Already-imported episodes are
unaffected, but one such frame anywhere in a folder fails that folder's next
import completely, so knowing beforehand is the whole value.

### The AI part, and what it is not allowed to do

`scripts/ai-digest.py` runs daily, reads the watchdog's findings and
Prometheus' firing alerts, and pushes a short plain-English digest to ntfy.

It does not detect anything, deliberately. A language model asked "is this
podcast missing episodes" is strictly worse than a `COUNT(*)`, and it fails
in a way you cannot alert on. Every fact in the digest comes from the checks
above, all of which alert on their own whether or not the digest ever runs.
The model's only job is to say which of nine findings will bite first, which
is the one part of this that is judgement rather than comparison.

So the failure mode is bounded. If Ollama is down, slow, or returns
something unusable, the script falls back to a plain deterministic summary
and still sends it. It never suppresses a finding and is never the reason
you hear about something late. The push carries the model's version with the
raw summary underneath it, so a badly phrased line is still checkable.

Two things keep it worth reading. It sends **nothing** when nothing is
wrong, because a nightly "all good" stops being read inside a week. And
alerts that fire permanently by design, `ImageUpdateAvailable` and the
`Watchdog` dead-man switch, are collapsed to a single count rather than
itemised, since otherwise they would be the entire digest every night.
Set `AI_DIGEST_ALWAYS_PUSH=1` to force one, which is how to test it.

### Model backend

Defaults to the local Ollama on `127.0.0.1:11434` using
`qwen3.5:4b` on this machine's GPU. Nothing leaves the network.

Nous' **Hermes Agent** is a desktop application rather than a server API, so
there is nothing there for a headless nightly job to call. The local
`qwen3.5:4b` is already installed. If a larger
hosted model is ever wanted, the endpoint is an ordinary OpenAI-compatible
`/chat/completions`:

```bash
AI_DIGEST_BASE_URL=https://<provider>/v1
AI_DIGEST_MODEL=<model>
AI_DIGEST_API_KEY_FILE=/path/to/key
```

That is a config change, not a code change. Be aware it sends podcast names,
alert text and hostnames to that provider, which the local default does not.

The daily schedule is not arbitrary. With
`OLLAMA_MAX_LOADED_MODELS=1`, every digest run can evict whatever model
Open WebUI had resident. Once a day is worth that; hourly would not be.

### Installing the timers

```bash
sudo cp systemd/mediastack-media-watchdog.{service,timer} \
        systemd/mediastack-ai-digest.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now mediastack-media-watchdog.timer mediastack-ai-digest.timer
```

As with every unit here, the shipped files carry `/home/youruser/...` and
the installed copies need the real path. Both scripts are safe to run by
hand at any time; the watchdog only reads, and the digest only reads and
pushes.

## Verification checklist

- `docker stack deploy -c docker-stack.yml mediastack` -- no
  undeclared-volume/secret errors.
- `docker service ls` -- all replicas up, nothing restart-looping.
- `cloudflared tunnel info mediastack` shows connected.
- `ss -tlnp` shows Traefik bound to 80 and 443. That is expected and not
  an exposure: those ports are published `mode: host` so Traefik sees real
  client IPs, ingress is still the tunnel, and the router forwards neither
  (see the 32443 section). This line used to read "nothing new bound to
  80/443", which stopped being true when entrypoint TLS landed.
- Any app URL redirects to Authentik login before showing the app, except
  routes explicitly listed in "The apps that are not forward-auth gated."
- Plex: start a transcoded stream, confirm `nvidia-smi` shows an
  ffmpeg process.
- `docker service update --force <service>` on something, confirm it
  recovers.
- Run `scripts/backup-local.sh` and `scripts/backup-offsite.sh`
  manually once; confirm output in `<backup-root>/local/` and
  `restic snapshots` (via
  `docker run --rm -e RESTIC_REPOSITORY -e RESTIC_PASSWORD -e B2_ACCOUNT_ID -e B2_ACCOUNT_KEY restic/restic snapshots`,
  sourcing `secrets/restic.env` first).
  Check the snapshot's **path list**, not just that it succeeded: a
  missing path is how an unset variable silently drops a whole tree from
  the backup, which has happened here.
- `RESTORE_INTERVAL_DAYS=0 scripts/verify-backups.sh` -- integrity, a file
  restore, and a database dump loaded into a throwaway Postgres, all
  asserted rather than assumed.
- `scripts/media-watchdog.py` -- reports 0 problems, and the **Media
  library watchdog** dashboard in Grafana renders.

## Kernel tuning

None. There was a `sysctl/99-mediastack-tuning.conf` setting
`vm.swappiness = 10`, and it was removed rather than installed, because the
reasoning behind it was wrong.

It argued that the default of 60 evicts idle anonymous pages too eagerly
and that a service stalls coming back in. That is a real effect when swap
is a file on disk. This host swaps to **zram**, which is a compressed block
device in RAM: "swapping" means compressing a page and keeping it in
memory, at roughly 3x, with no disk involved. The latency it was meant to
avoid does not exist here, and discouraging zram use trades cheap
compression for holding uncompressed pages instead.

Left at the default 60 deliberately. If swap ever moves back to a disk
file, the original argument becomes valid again and is worth revisiting.

## Rotating a secret

There are three shapes here, and only the first is a Docker secret.

### Docker secrets

```bash
docker secret rm <name>
# update the services referencing it (docker service update, or redeploy the stack)
./scripts/init-secrets.sh   # re-creates it (skips ones that already exist otherwise)
```

### OIDC client secrets held in two UIs

Four apps do real OIDC against Authentik and keep their own copy of the
client secret in their own database. Nothing enforces that the two copies
match, because neither lives in compose or in this repo:

| App | Authentik provider | App-side copy lives in |
|---|---|---|
| Audiobookshelf | `Audiobookshelf OIDC` | `audiobookshelf_config` (SQLite) |
| Immich | `Immich OIDC` | `immich_db_data` |
| Cleanuparr | `Cleanuparr OIDC` | `cleanuparr_config` |
| Portainer | `Portainer OIDC` | `portainer_data` |

Rotating is the same two steps for all four:

1. **Authentik** -> Applications -> Providers -> the provider above ->
   Edit. **Paste a new value over the Client Secret field.** Do NOT clear
   it: Authentik generates a secret only when the provider is created, so
   clearing the field saves it *empty* and breaks OIDC with nothing in
   the UI to say so. Verified the hard way -- a cleared field read back
   as length 0 against 128 for an untouched provider.

   Generate one in Authentik's own format (128 alphanumeric characters):

   ```bash
   python3 -c "import secrets,string; a=string.ascii_letters+string.digits; \
     print(''.join(secrets.choice(a) for _ in range(128)))"
   ```
2. **The app** -> its own authentication settings -> paste into Client
   Secret -> Save.

Do them back to back. Between the two, OIDC login fails with
`invalid_client`: Authentik rejects the exchange because the app is still
sending the old secret. You are not locked out, because every one of
these keeps local login enabled alongside OIDC (Audiobookshelf's
`authActiveAuthMethods` is `['local', 'openid']`, and the others behave
the same way). Existing sessions are unaffected either way -- they are
the app's own tokens, and the client secret is only used during a fresh
exchange.

To check what a provider currently holds without going through the UI:

```bash
docker exec $(docker ps -qf name=mediastack_postgres) \
  psql -U authentik -d authentik -tAc \
  "select p.name, length(o.client_secret)
     from authentik_providers_oauth2_oauth2provider o
     join authentik_core_provider p on p.id = o.provider_ptr_id;"
```

A length of 0 means the secret was cleared rather than replaced. 128 is
what a healthy one looks like.

The failure signature, if a rotation is half-applied:

```bash
docker service logs mediastack_authentik-server --since 5m 2>&1 \
  | grep -i "invalid_client\|client_secret"
```

Worth knowing what this looks like when it goes wrong months later: OIDC
logins fail while local logins keep working, which reads like an
Authentik outage rather than two strings that no longer match.

### OIDC client secrets held in .env

Open WebUI is the exception: its secret is an environment variable
(`OPENWEBUI_CLIENT_SECRET` in `.env`, provider `Open WebUI OIDC`), not a
field in its UI. Rotate it in Authentik, update `.env`, then redeploy so
the new value reaches the container:

```bash
./scripts/deploy.sh ai
```

The forward-auth providers -- the lowercase ones in Authentik's provider
list (`grafana`, `sonarr`, `browse` and so on) -- have client secrets
too, but nothing outside Authentik ever holds a copy. The outpost does
the exchange, so those rotate in Authentik alone with nothing to keep in
step.

## Troubleshooting scripts

How to run every script, scheduled or not, is in
[scripts/README.md](scripts/README.md).

None of these run on a schedule. They exist because something already
went wrong once, took an evening to work out, and turned out to have a
one-line diagnosis in hindsight -- so the next time it (or something
shaped like it) happens, the diagnosis is a command instead of a
rediscovery.

**`scripts/arr/test-all-indexers.sh`** force-tests every indexer in
Prowlarr, Radarr, Sonarr and Lidarr and prints each app's own indexer
health afterward. The reason it needs to exist at all: these apps don't
share one opinion about whether an indexer is working. Each one tracks
its own failures independently, so fixing whatever actually broke
(a proxy, DNS, the VPN, anything upstream of "can this app reach the
internet") only clears the app you happened to be looking at -- the
others keep quietly refusing every search with "unavailable due to
failures for more than 6 hours" until each of *them* sees a fresh
success too. Found out about this the hard way when fixing Prowlarr's
proxy credentials did nothing for Sonarr or Radarr, both of which had
been independently sulking for the same reason the whole time. Run this
after fixing anything that could have interrupted indexer reachability,
not just the one app you were staring at. LazyLibrarian and Mylar3 are
Prowlarr-synced too but built on entirely different codebases, so they
don't speak this API and aren't included.

**`scripts/check-shared-secrets.sh`** checksums (never prints) the pairs
of credentials in this stack that are supposed to hold the same value
but come from two genuinely independent places, and says so if they've
quietly drifted apart. Right now there's exactly one such pair:
`vpn-client`'s proxy password lives in a plain file
(`docker-compose.download.yml` isn't a Swarm deployment, so it can't use
a real Swarm secret), while everything else that needs the same value
holds a Swarm secret instead. Nothing keeps these in sync automatically
-- they agree only because someone made them agree, once. They stopped
agreeing at some point with zero warning, and every symptom pointed at
almost anything *except* two credentials no longer matching. If this
stack ever grows another case of "one value, kept in two unrelated
systems by convention," add it to the list in this script rather than
trusting the convention to hold.

**`scripts/check-swarm-zombies.sh`** compares, across every node, how
many containers are actually running for a Swarm service against how
many the service's own replica count says there should be. Docker Swarm
can apparently lose track of a container without actually stopping it:
found a Prowlarr instance that `docker ps` still showed as happily
running for hours after `docker service ps` had already declared that
exact task dead and started a replacement -- two live copies of the same
app, sharing the same config database, and Swarm only aware of one of
them. `docker service update --force` looks like the likely trigger.
Worth running any time an app's behavior doesn't match what its config
says it should be doing, and worth making a habit of after any
`--force` update specifically.

## License

MIT. See [LICENSE](LICENSE). The apps this stack runs are separate projects and keep their own licenses.
