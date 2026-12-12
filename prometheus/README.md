# prometheus

Prometheus scrape configuration, alert rules and probe targets. The whole directory is mounted read-only at `/etc/prometheus` in the `prometheus` service of `docker-stack.yml`.

## Layout

| Path | What it is |
|---|---|
| `prometheus.yml` | Scrape jobs: the stack's exporters, Traefik, Alertmanager, Diun, Suricata, CrowdSec, the antivirus exporter, and the blackbox probes. Tracked and generic. |
| `rules/alerts.yml.template` | The main alert rules (about 76). Rendered to `rules/alerts.yml` from `.env` by `scripts/render-config.py`, so deployment details never sit in git. |
| `rules/antivirus.yml`, `conversions.yml`, `ids.yml` | Alerts for the scanner, media conversions, and Suricata plus CrowdSec. |
| `rules-archived/bridge.yml` | Filtering-bridge alerts, parked while that box is out of service. |
| `targets/*.json.example` | Sample probe target lists. |
| `targets/*.json` | The real lists, generated and git-ignored. |

## Generated files

Prometheus does no environment substitution, so anything that holds a domain or address is generated:

- **Targets:** run `./scripts/gen-prometheus-targets.sh` after changing `COMMON_DOMAIN` or `COMMON_LAN_IP`. It writes `targets/*.json` from `.env`. Prometheus re-reads target files by itself.
- **Alert rules:** `./scripts/deploy.sh stack` renders `rules/alerts.yml`. By hand: `set -a; . ./.env; python3 scripts/render-config.py`.

## Changing things

- **Reload rules:** `docker exec $(docker ps -q -f name=mediastack_prometheus) kill -HUP 1`.
- **Scrape config changes** need a restart: `docker service update --force mediastack_prometheus`.
- **Validate a rule file:** `promtool check rules prometheus/rules/<file>.yml` (inside the container, or any host with promtool).
- **Add an alert:** put it in the matching rules file with a `summary` and `description` annotation, a sensible `for:`, and guard it against low sample counts if it divides two counters. Alerts route through Alertmanager to ntfy.

## Probe targets

| Job | What it checks |
|---|---|
| `blackbox-gated` | Apps behind Authentik: expects a login redirect. |
| `blackbox-open` | Apps meant to be public: expects a normal response. |
| `blackbox-origin` | The TLS certificate Traefik serves at the origin (one probe covers every hostname, since they share a wildcard). |
| `blackbox-dns`, `-dns-blocked`, `-dns-aaaa` | Each configured resolver answers normal and AAAA lookups, and Pi-hole blocks a known ad domain. Probing both resolvers shows which path broke. |
| `blackbox-home-*`, `home-services` | The separate home-services compose. |
| `bridge-node` | The filtering bridge's own node_exporter. Skipped when `COMMON_BRIDGE_HOST` is unset. |

## Related

- `grafana/provisioning/` draws these metrics.
- `alert-relay/` turns Alertmanager alerts into ntfy pushes.
