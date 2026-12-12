# crowdsec

Configuration for CrowdSec, the intrusion-detection and ban engine that watches the stack's edge. It reads Traefik's access log, judges both behavior over time and single requests, and pushes bans to the Traefik bouncer. Security events are sent to Alertmanager, so they reach your phone through the same pipeline as every other alert.

The container is defined in `docker-stack.yml` (service `crowdsec`). Each file here is bind-mounted read-only into it, so editing a file takes effect after the service restarts.

## Files

| File | Mounted as | What it does |
|---|---|---|
| `acquis.yaml` | `/etc/crowdsec/acquis.yaml` | Log sources to read. Traefik's access log, with the `traefik` parser type. |
| `acquis-appsec.yaml` | `acquis.d/appsec.yaml` | The AppSec (WAF) listener on port 7422. Traefik's bouncer sends each request here for payload inspection. Detect only for now, the bouncer does not act on its verdict yet. |
| `appsec-config.yaml` | `appsec-configs/mediastack-appsec.yaml` | A local copy of the default AppSec rule set with the experimental rules left out. Kept here so a collection update cannot silently restore them. |
| `whitelist.yaml.template` | `parsers/s02-enrich/mediastack-whitelist.yaml` | Never ban the stack's own networks. Rendered to `whitelist.yaml` from `.env` subnets by `scripts/render-config.py`. |
| `whitelist-appnoise.yaml` | `parsers/s02-enrich/mediastack-appnoise.yaml` | Ignore the harmless noise that logged-in web apps generate (capability probes, missing manifests) so it cannot get an authenticated user banned. The file explains the principle. |
| `notification-alertmanager.yaml` | `notifications/alertmanager.yaml` | Posts decisions to Alertmanager, giving deduplication, grouping and silencing before ntfy. |
| `profiles.yaml` | `profiles.yaml` | What a fired alert turns into: which IPs get banned, for how long (for example a week for repeat offenders), and which decisions are sent to Alertmanager. Its header is a warning, read it before touching bouncers. |

## Rendered file

`whitelist.yaml` is generated and git-ignored. `./scripts/deploy.sh stack` renders it, or run `set -a; . ./.env; python3 scripts/render-config.py` by hand. Never edit the generated file.

## Changing configuration

1. Edit the file in this directory.
2. Restart the service: `docker service update --force mediastack_crowdsec`.
3. Check it loaded: `docker exec $(docker ps -q -f name=mediastack_crowdsec) cscli metrics`.

## Gotchas

- **Do not delete bouncer registrations.** `cscli bouncers delete` also revokes the key, and the Traefik plugin fails closed, so every site returns 403. `profiles.yaml` has the full story.
- A false positive on a whitelisted network would take the stack offline rather than stop an attacker, which is why the infrastructure whitelist is evaluated before any scenario.
- After a Traefik restart, force-restart cloudflared so the tunnel reconnects.

## Related

- `traefik/dynamic/dynamic.yml` holds the bouncer and AppSec middleware.
- `prometheus/rules/ids.yml` has the alerts for CrowdSec and Suricata, and `grafana/provisioning/dashboards/ids.json` shows them.
- `scripts/crowdsec-geo.py` exports where alerts come from.
