#!/usr/bin/env bash
# Morning rounds: is anything on fire? One read-only pass over nodes,
# services, containers, timers, backups and alerts. Run on the manager.
#
#   ./scripts/status.sh
#
# Exit 0 when everything is fine, 1 when something needs a look.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi
BACKUPS="${COMMON_BACKUP_LOCAL:-/mnt/Storage/.backups/local}"

problems=0
section() { printf '\n== %s\n' "$1"; found=0; }
bad() { printf '  PROBLEM  %s\n' "$1"; problems=$((problems + 1)); found=1; }
ok() { [ "$found" -eq 0 ] && printf '  ok       %s\n' "$1"; }

if ! docker info >/dev/null 2>&1; then
  echo "Docker is not responding." >&2
  exit 1
fi

section "Nodes"
while read -r name state availability; do
  [ "$state" = Ready ] && [ "$availability" = Active ] || bad "$name is $state / $availability"
done < <(docker node ls --format '{{.Hostname}} {{.Status}} {{.Availability}}')
ok "all nodes ready"

section "Swarm services"
while read -r name replicas _; do
  [ "${replicas%/*}" = "${replicas#*/}" ] || bad "$name has $replicas running"
done < <(docker service ls --format '{{.Name}} {{.Replicas}}')
ok "all services at full strength"

section "Standalone containers (this node)"
while IFS='|' read -r name state status swarm project; do
  [ -z "$swarm" ] && [ -n "$project" ] || continue
  case "$state" in
    running) [[ "$status" == *unhealthy* ]] && bad "$name is unhealthy" ;;
    # ComfyUI is started only when wanted.
    *) [[ "$name" == *comfyui* ]] || bad "$name is $state ($status)" ;;
  esac
done < <(docker ps -a --format '{{.Names}}|{{.State}}|{{.Status}}|{{.Label "com.docker.swarm.service.name"}}|{{.Label "com.docker.compose.project"}}')
ok "all running"

section "Scheduled jobs"
while read -r unit; do
  [ -n "$unit" ] && bad "$unit failed (journalctl -u $unit)"
done < <(systemctl list-units --state=failed --plain --no-legend 'mediastack-*' 2>/dev/null | awk '{print $1}')
timers=$(systemctl list-unit-files --plain --no-legend 'mediastack-*.timer' 2>/dev/null | awk '{print $1}')
[ -n "$timers" ] || bad "no mediastack timers are installed"
for t in $timers; do
  systemctl is-active --quiet "$t" || bad "$t is installed but not running"
done
ok "no failed jobs, all timers active"

section "Backups"
now=$(date +%s)
age_hours() { echo $(((now - $1) / 3600)); }
newest=$(find "$BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '20*' -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
if [ -z "$newest" ]; then
  bad "no local backup in $BACKUPS"
else
  h=$(age_hours "${newest%.*}")
  if [ "$h" -gt 36 ]; then bad "newest local backup is ${h}h old"; else echo "  local backup: ${h}h old"; fi
fi
metrics=$(docker run --rm -v node_exporter_textfile:/t:ro alpine \
  sh -c 'cat /t/backup_offsite.prom /t/backup_verify.prom 2>/dev/null')
last=$(awk '$1 == "mediastack_backup_last_success_timestamp_seconds" {printf "%d", $2}' <<<"$metrics")
if [ -z "$last" ] || [ "$last" -eq 0 ]; then
  bad "no successful off-site backup on record"
else
  h=$(age_hours "$last")
  if [ "$h" -gt 36 ]; then bad "last good off-site backup was ${h}h ago"; else echo "  off-site backup: ${h}h old"; fi
fi

for check in integrity restore db_restore; do
  [ "$(awk -v m="mediastack_backup_verify_${check}_success" '$1 == m {print $2}' <<<"$metrics")" = 1 ] ||
    bad "backup verification: $check test has not passed"
done
ran=$(awk '$1 == "mediastack_backup_verify_last_run_timestamp_seconds" {printf "%d", $2}' <<<"$metrics")
if [ -n "$ran" ] && [ "$(age_hours "$ran")" -gt 216 ]; then
  bad "backups have not been verified for $(($(age_hours "$ran") / 24)) days"
fi

section "Firing alerts"
# Asked of Alertmanager, not Prometheus: only Alertmanager knows which alerts
# you have silenced. Info-level ones are listed but not counted as problems.
if am=$(docker ps -qf name=mediastack_alertmanager. | head -1) && [ -n "$am" ] &&
   alerts=$(docker exec "$am" amtool alert query -o json --alertmanager.url=http://127.0.0.1:9093 2>/dev/null); then
  while read -r severity line; do
    case "$severity" in
      "") ;;
      info) printf '  note     %s\n' "$line" ;;
      *) bad "$line" ;;
    esac
  done < <(python3 -c '
import collections, json, sys
c = collections.Counter((a["labels"].get("severity", "?"), a["labels"].get("alertname", "?"))
                        for a in json.load(sys.stdin) if a["labels"].get("alertname") != "Watchdog")
for (severity, name), n in sorted(c.items()):
    print(f"{severity} {name} x{n}")' <<<"$alerts")
  ok "none"
else
  bad "could not ask Alertmanager"
fi

echo
if [ "$problems" -eq 0 ]; then echo "All good."; else echo "$problems item(s) need a look."; fi
[ "$problems" -eq 0 ]
