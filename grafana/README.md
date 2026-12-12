# grafana

Grafana provisioning: the datasources and dashboards load from files here, so they survive a rebuilt data volume and every change is reviewable in git.

The `grafana` service in `docker-stack.yml` mounts `./grafana/provisioning` read-only at `/etc/grafana/provisioning`. Anything outside that folder is not visible to the container.

## Layout

```
provisioning/
  datasources/
    prometheus.yml     metrics (Prometheus)
    loki.yml           logs (Loki, http://loki:3100)
  dashboards/
    dashboards.yml     tells Grafana to load every JSON file in this folder into a "mediastack" folder
    *.json             the dashboards
dashboards-archived/   dashboards kept for reference, not loaded
```

## Dashboards

| File | Title | Shows |
|---|---|---|
| `antivirus.json` | Antivirus (ClamAV) | Scan progress, infected and skipped files, scanner health |
| `conversions.json` | Media Conversions | Tdarr queue and GPU use |
| `diun.json` | Image updates (Diun) | Which images have newer versions |
| `ids.json` | Intrusion detection (Suricata + CrowdSec) | Alerts, bans, sources |
| `logs.json` | Logs | What logs exist and where to look |
| `media-watchdog.json` | Media library watchdog | Library consistency checks |
| `routers.json` | Routers (AiMesh) | Router metrics |

`dashboards-archived/bridge.json` is the filtering-bridge dashboard, parked while that box is out of service. To bring it back, move it into `provisioning/dashboards/` and restart Grafana.

## Adding or changing a dashboard

1. Build or edit it in the Grafana UI, then export the JSON (Share, Export, tick "Export for sharing externally").
2. Save it into `provisioning/dashboards/<name>.json`. Keep `"id": null` and a stable `"uid"`.
3. Restart or wait for the provider's refresh: `docker service update --force mediastack_grafana`.

UI edits to a provisioned dashboard are not saved back to the file. Export again, or the change is lost on the next restart.

## Related

- `prometheus/` holds the data these panels query.
- Sign-in uses Grafana's auth proxy: it trusts the username header Authentik adds at Traefik, so Grafana is only reachable through the gated route.
