#!/usr/bin/env bash
# Pulls and redeploys every currently-running service EXCEPT the ones
# below, reporting/applying only the ones with a genuinely newer digest
# upstream. Manual, on-demand only -- nothing here runs on a schedule.
# copilot-instructions.md is explicit that automatic image mutation is not
# to be added (Diun stays notification-only); this script does not change
# that, it just removes the "type each `docker pull` / `service update` by
# hand" tedium of a decision a human still has to run.
#
# Usage:
#   ./scripts/roll-unpinned.sh              # pull + redeploy anything outdated
#   ./scripts/roll-unpinned.sh -WhatIf       # report only, change nothing
#   ./scripts/roll-unpinned.sh -DryRun       # same as -WhatIf
#
# "Outdated" means what is RUNNING differs from what the tag now points at,
# not "this pull downloaded something". A dry run downloads the images, so
# the real run that follows it downloads nothing and must still see them.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    -WhatIf|--whatif|-DryRun|--dry-run) DRY_RUN=true ;;
    *)
      echo "Usage: $0 [-WhatIf|-DryRun]" >&2
      exit 1
      ;;
  esac
done

set -a
source .env
set +a

# Deliberately pinned / data-sensitive, excluded even when their tag
# happens to float. Traefik and Authentik require the manual release-note
# review in .claude/skills/is-it-new/SKILL.md; traefik-manager can rewrite
# Traefik's own auth; the rest are the stack's databases/caches. Everything
# NOT listed here is judged purely on whether a pull actually finds a newer
# digest, regardless of whether its tag looks like :latest or an exact pin --
# an exact pin with nothing new upstream is a no-op either way.
#
# mediastack_pinepods is excluded for a different reason: its image is
# built locally (see `stack` in deploy.sh), never pulled from a registry,
# so `docker pull` against it always fails.
SWARM_EXCLUDE=(
  mediastack_traefik
  mediastack_authentik-server
  mediastack_authentik-worker
  mediastack_traefik-manager
  mediastack_postgres
  mediastack_redis
  mediastack_immich-postgres
  mediastack_immich-redis
  mediastack_pinepods-postgres
  mediastack_pinepods-valkey
  mediastack_mattermost-postgres
  mediastack_pinepods
)
STANDALONE_EXCLUDE=(
  audiomuse-postgres
  # Holds the Obsidian vault's sync state; pinned to the 2 series because
  # a major bump migrates its database. Updated deliberately.
  syncthing
)

# Standalone compose files this repo knows about; mirrors deploy.sh's list.
COMPOSE_FILES=(download plex dns ai tdarr audiomuse hermes ids i2p home)

is_excluded() {
  local name="$1"; shift
  local item
  for item in "$@"; do
    [ "$item" = "$name" ] && return 0
  done
  return 1
}

updated=0
would_update=0
failed=0

# Every check downloads an image, and a full pass can be tens of gigabytes.
# A full disk takes databases and DNS down with it, so stop well short. btrfs
# can also run out while df still shows room, when nothing is unallocated.
MIN_FREE_GB="${MIN_FREE_GB:-25}"
DOCKER_DIR=$(docker info --format '{{.DockerRootDir}}')

require_space() {
  local free unallocated
  free=$(df -BG --output=avail "$DOCKER_DIR" | tail -1 | tr -dc '0-9')
  if [ "$free" -lt "$MIN_FREE_GB" ]; then
    echo "STOPPING: ${free} GB free for Docker, need ${MIN_FREE_GB} (MIN_FREE_GB)." >&2
    echo "Clear unused images with: docker image prune" >&2
    exit 1
  fi
  [ "$(df --output=fstype "$DOCKER_DIR" | tail -1)" = btrfs ] || return 0
  # Docker's folder is root-only and btrfs has to open the path it is given, so
  # ask about the nearest parent this user can read: same filesystem.
  local dir="$DOCKER_DIR"
  while [ ! -r "$dir" ] || [ ! -x "$dir" ]; do dir=$(dirname "$dir"); done
  unallocated=$(btrfs filesystem usage -b "$dir" 2>/dev/null | awk '/Device unallocated/ {print $NF}') || unallocated=""
  if [ -n "$unallocated" ] && [ "$unallocated" -lt 2000000000 ]; then
    echo "STOPPING: btrfs has under 2 GB unallocated. Run: sudo btrfs balance start -dusage=50 /" >&2
    exit 1
  fi
}
require_space

echo "== Swarm services =="
for svc in $(docker service ls --format '{{.Name}}'); do
  if is_excluded "$svc" "${SWARM_EXCLUDE[@]}"; then
    continue
  fi
  # Swarm records the digest it deployed: repo:tag@sha256:...
  spec=$(docker service inspect "$svc" --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}')
  image=${spec%@*}
  require_space
  if ! docker pull --quiet "$image" >/dev/null 2>&1; then
    echo "SKIP (pull failed): $svc  ($image)"
    continue
  fi
  if [ "$spec" = "$image" ]; then
    echo "SKIP (no deployed digest to compare): $svc  ($image)"
    continue
  fi
  digests=$(docker image inspect "$image" --format '{{join .RepoDigests " "}}')
  [[ "$digests" == *"${spec#*@}"* ]] && continue
  if $DRY_RUN; then
    echo "WOULD UPDATE: $svc  ($image)"
    would_update=$((would_update + 1))
  else
    echo "UPDATING: $svc  ($image)"
    if docker service update --image "$image" --with-registry-auth "$svc" >/dev/null; then
      updated=$((updated + 1))
    else
      echo "FAILED: $svc" >&2
      failed=$((failed + 1))
    fi
  fi
done

echo "== Standalone compose =="
for f in "${COMPOSE_FILES[@]}"; do
  file="docker-compose.$f.yml"
  [ -f "$file" ] || continue
  for svc in $(docker compose -f "$file" config --services 2>/dev/null); do
    if is_excluded "$svc" "${STANDALONE_EXCLUDE[@]}"; then
      continue
    fi
    container_id=$(docker compose -f "$file" ps -q "$svc" 2>/dev/null || true)
    [ -z "$container_id" ] && continue  # not running, skip
    image=$(docker inspect "$container_id" --format '{{.Config.Image}}')
    require_space
    if ! docker pull --quiet "$image" >/dev/null 2>&1; then
      echo "SKIP (pull failed): $svc  ($image)  [$file]"
      continue
    fi
    running=$(docker inspect "$container_id" --format '{{.Image}}')
    latest=$(docker image inspect "$image" --format '{{.Id}}')
    [ "$running" = "$latest" ] && continue
    if $DRY_RUN; then
      echo "WOULD UPDATE: $svc  ($image)  [$file]"
      would_update=$((would_update + 1))
      continue
    fi
    echo "UPDATING: $svc  ($image)  [$file]"
    # The download stack goes through deploy.sh: qbittorrent lives inside
    # vpn-client's network, and the private browsers' proxy has to be told
    # when vpn-client is replaced.
    if [ "$f" = download ]; then
      ./scripts/deploy.sh download >/dev/null && ok=true || ok=false
    else
      docker compose -f "$file" up -d "$svc" >/dev/null && ok=true || ok=false
    fi
    if $ok; then
      updated=$((updated + 1))
    else
      echo "FAILED: $svc  [$file]" >&2
      failed=$((failed + 1))
    fi
  done
done

echo "=================================="
if $DRY_RUN; then
  echo "Would update: $would_update (nothing changed, -WhatIf/-DryRun)"
else
  echo "Updated: $updated  Failed: $failed"
fi
[ "$failed" -eq 0 ]
