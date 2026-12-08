#!/usr/bin/env bash
# Is anything living outside the safety net? The backup scripts work from
# lists, and a new app does not add itself to a list. This compares what
# Docker actually holds on this node against what the backups pick up.
#
#   ./scripts/check-backup-coverage.sh
#
# Read-only. Exit 1 if something is not covered. Fix by adding it to VOLUMES
# in backup-local.sh AND backup-offsite.sh (or to SKIP below, with a reason),
# or for a database to DATABASES in dump-databases.sh.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi

# Volumes left out on purpose.
SKIP=(
  loki_data              # logs
  promtail_positions     # log read positions
  suricata_logs          # logs
  traefik_logs           # logs
  tdarr_logs             # logs
  node_exporter_textfile # metrics, rewritten every few minutes
  clamav_db              # virus definitions, re-downloaded
  immich_model_cache     # models, re-downloaded
  suricata_rules         # rules, re-downloaded
  traefik_plugins        # plugins, re-downloaded
  registry_data          # images, rebuilt by deploy.sh
  pinepods_backups       # PinePods' own export folder
  audiomuse_temp_flask   # scratch
  audiomuse_temp_worker  # scratch
)

# The names inside a VOLUMES=( ... ) block, comments removed.
volume_list() {
  sed -n '/^VOLUMES=($/,/^)$/p' "$1" | sed -e '1d;$d' -e 's/#.*//' | tr -s ' \t' '\n' | grep .
}

local_list=$(volume_list scripts/backup-local.sh)
offsite_list=$(volume_list scripts/backup-offsite.sh)
if [ -z "$local_list" ] || [ -z "$offsite_list" ]; then
  echo "Could not read the VOLUMES lists from the backup scripts." >&2
  exit 2
fi

missing=0
miss() { echo "NOT COVERED  $1"; missing=$((missing + 1)); }

echo "== Docker volumes"
for vol in $(docker volume ls --format '{{.Name}}'); do
  [[ "$vol" =~ ^[0-9a-f]{64}$ ]] && continue
  [[ " ${SKIP[*]} " == *" $vol "* ]] && continue
  grep -qx "$vol" <<<"$local_list" || miss "$vol (not in backup-local.sh)"
  grep -qx "$vol" <<<"$offsite_list" || miss "$vol (not in backup-offsite.sh)"
done

echo "== Databases"
dumped=$(sed -n '/^DATABASES=($/,/^)$/p' scripts/dump-databases.sh | grep -oE ':[^"]+' | tr -d ':')
while read -r name image; do
  [[ "$image" == *postgres* ]] || continue
  covered=false
  for filter in $dumped; do
    [[ "$name" == *"$filter"* ]] && covered=true
  done
  $covered || miss "database in $name (not in dump-databases.sh)"
done < <(docker ps --format '{{.Names}} {{.Image}}')

echo "== Folders apps can write to"
# .appdata and COMMON_APPDATA are backed up whole. Media and the file share
# are deliberately not backed up. The repo itself is in git.
roots=("$(pwd)" "${COMMON_APPDATA:-/nonexistent}" "${COMMON_MEDIA:-/mnt/Media}" "${COMMON_STORAGE:-/mnt/Storage}" /var /run /tmp /dev /sys /proc)
ids=$(docker ps -q)
# shellcheck disable=SC2086
while read -r src; do
  [ -n "$src" ] || continue
  inside=false
  for root in "${roots[@]}"; do
    [[ "$src" == "$root" || "$src" == "$root"/* ]] && inside=true
  done
  $inside || miss "folder $src"
done < <([ -n "$ids" ] && docker inspect $ids --format '{{range .Mounts}}{{if and (eq .Type "bind") .RW}}{{.Source}}{{println}}{{end}}{{end}}' | sort -u)

echo
if [ "$missing" -eq 0 ]; then
  echo "Everything on this node is covered or deliberately skipped."
else
  echo "$missing gap(s). Worker nodes are covered separately by their own backup job."
fi
[ "$missing" -eq 0 ]
