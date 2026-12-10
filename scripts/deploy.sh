#!/usr/bin/env bash
# `docker stack deploy` does NOT read .env automatically the way
# `docker compose` does -- it only substitutes from the current shell's
# exported environment. This wraps that so COMMON_* vars from .env always
# make it into the stack. Usage:
#   ./scripts/deploy.sh stack       # docker stack deploy (core swarm stack)
#   ./scripts/deploy.sh download    # docker compose -f docker-compose.download.yml up -d
#   ./scripts/deploy.sh plex        # docker compose -f docker-compose.plex.yml up -d
#   ./scripts/deploy.sh dns         # docker compose -f docker-compose.dns.yml up -d (Pi-hole)
#   ./scripts/deploy.sh ai          # docker compose -f docker-compose.ai.yml up -d (Ollama + Open WebUI)
#   ./scripts/deploy.sh comfyui     # ComfyUI, built and left stopped; its gate starts it on a visit
#   ./scripts/deploy.sh tdarr       # docker compose -f docker-compose.tdarr.yml up -d
#   ./scripts/deploy.sh audiomuse   # docker compose -f docker-compose.audiomuse.yml up -d (AudioMuse-AI)
#   ./scripts/deploy.sh ids         # docker compose -f docker-compose.ids.yml up -d (Suricata + CrowdSec)
#   ./scripts/deploy.sh i2p         # docker compose -f docker-compose.i2p.yml up -d (I2P router)
#   ./scripts/deploy.sh configured  # deploy COMMON_DEPLOYMENT_COMPONENTS in order
#   ./scripts/deploy.sh recovery    # deploy COMMON_RECOVERY_COMPONENTS in order
#   ./scripts/deploy.sh home        # Home Assistant + Scrutiny
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

UP_FLAGS=""
set -a
source .env
set +a

python3 scripts/validate-env.py

# A repo that was moved or renamed leaves COMMON_CONFIG pointing at the old
# place, and apps would start against empty folders there.
if [ ! -d "${COMMON_CONFIG:-}" ]; then
  echo "COMMON_CONFIG=${COMMON_CONFIG:-<unset>} does not exist." >&2
  echo "If you moved this repo, set it to $(pwd -P)/.appdata in .env," >&2
  echo "then re-run ./scripts/install-units.sh." >&2
  exit 1
fi

# Materialize deployment-specific configs kept out of Git. Safe and
# idempotent; templates are the source of truth.
deploy_component() {
case "$1" in
  stack)
    ./scripts/swarm-preflight.sh
    python3 scripts/render-config.py
    # Built directly under the registry-qualified tag so it matches
    # docker-stack.yml's `image:` exactly -- Docker treats
    # ${COMMON_LAN_IP}:5000/x and localhost:5000/x as different registries
    # even when both resolve to the same server, so build/push/deploy all
    # have to agree on the one string.
    docker build --quiet \
      --tag "${COMMON_LAN_IP}:5000/c2mediaserverstack/pinepods:nightly20260911-upstream-09c3dcd" \
      --file pinepods/Dockerfile pinepods >/dev/null
    docker build --quiet \
      --tag "${COMMON_LAN_IP}:5000/c2mediaserverstack/zork:1" \
      --file zork/Dockerfile zork >/dev/null
    # Local-only additions (not tracked): docker-stack.local.yml adds services,
    # traefik/dynamic/local.yml adds Traefik routes and middlewares. The
    # latter must exist, because the websecure entrypoint calls `edge-hook`.
    [ -f traefik/dynamic/local.yml ] || cp traefik/local.yml.example traefik/dynamic/local.yml
    local_stack=()
    [ -f docker-stack.local.yml ] && local_stack=(-c docker-stack.local.yml)
    docker stack deploy -c docker-stack.yml "${local_stack[@]}" mediastack
    # Push after deploy, not before: on a from-scratch bootstrap the
    # registry service does not exist until this same deploy creates it.
    # Non-fatal, same reasoning as roll-unpinned.sh's pull failures --
    # every other node still runs whatever it already had, this only
    # means a node with none of that image yet cannot schedule it until
    # the next successful push.
    for _ in $(seq 1 10); do
      curl -sf "http://${COMMON_LAN_IP}:5000/v2/" >/dev/null 2>&1 && break
      sleep 1
    done
    docker push "${COMMON_LAN_IP}:5000/c2mediaserverstack/pinepods:nightly20260911-upstream-09c3dcd" \
      || echo "WARNING: could not push pinepods to the registry, nodes without a local copy cannot run it yet" >&2
    docker push "${COMMON_LAN_IP}:5000/c2mediaserverstack/zork:1" \
      || echo "WARNING: could not push zork to the registry, nodes without a local copy cannot run it yet" >&2
    ;;
  download)
    docker compose -f docker-compose.download.yml up -d $UP_FLAGS
    # The private browsers' Squid (sync-private-browsers.py) looked up
    # vpn-client's address once, when it started. A recreated vpn-client has
    # a new address and Squid keeps dialing the old one for up to an hour, so
    # every browser would stay broken. Restart it so they recover now.
    # Best-effort: no node configured, or unreachable, is not a deploy failure.
    if [ -n "${BROWSER_NODE_SSH:-}" ]; then
      ssh -o BatchMode=yes -o ConnectTimeout=5 "$BROWSER_NODE_SSH" \
        'docker restart browser-egress' >/dev/null 2>&1 \
        && echo "restarted browser-egress so it re-resolves vpn-client" || true
    fi
    ;;
  plex)
    docker compose -f docker-compose.plex.yml up -d $UP_FLAGS
    ;;
  dns)
    docker compose -f docker-compose.dns.yml up -d $UP_FLAGS
    ;;
  ai)
    docker compose -f docker-compose.ai.yml up -d $UP_FLAGS
    ;;
  comfyui)
    # The gate runs; ComfyUI is only created, and started by a visit.
    docker compose -f docker-compose.comfyui.yml up -d $UP_FLAGS comfy-sock comfy-gate
    docker compose -f docker-compose.comfyui.yml up --no-start --build $UP_FLAGS comfyui
    ;;
  tdarr)
    docker compose -f docker-compose.tdarr.yml up -d $UP_FLAGS
    ;;
  audiomuse)
    docker compose -f docker-compose.audiomuse.yml up -d $UP_FLAGS
    ;;
  hermes)
    docker compose -f docker-compose.hermes.yml up -d $UP_FLAGS
    ;;
  ids)
    docker compose -f docker-compose.ids.yml up -d $UP_FLAGS
    ;;
  i2p)
    docker compose -f docker-compose.i2p.yml up -d $UP_FLAGS
    ;;
  home)
    python3 scripts/render-config.py
    docker compose -f docker-compose.home.yml up -d $UP_FLAGS
    ;;
  *)
    echo "Unknown deployment component: $1" >&2
    exit 1
    ;;
esac
}

case "${1:-}" in
  configured)
    for component in ${COMMON_DEPLOYMENT_COMPONENTS:-stack}; do
      deploy_component "$component"
    done
    ;;
  recovery)
    # Unattended (run by mediastack-recovery.service after a reboot), so one
    # component failing must not stop the rest from being tried. A stray
    # container name conflict on `download` silently left `ids` and `home`
    # never re-applied for 21 hours after a reboot -- `set -e` on the loop
    # itself turned one bad recreate into every component after it never
    # running. Still exits non-zero if anything failed, so the systemd unit
    # shows failed and `systemctl status mediastack-recovery.service` says
    # which component, but every component gets a chance regardless.
    #
    # --no-recreate: this only brings back what is down after a reboot. Without
    # it, a newer :latest image made compose recreate a running container, and
    # a leftover <id>_name container from an interrupted recreate turned that
    # into a name conflict that failed the whole unit (scrutiny, 2026-10-17).
    # Pulling and swapping images is the job of an explicit deploy.
    UP_FLAGS="--no-recreate"
    failed=()
    for component in ${COMMON_RECOVERY_COMPONENTS-dns download plex ids}; do
      echo "== recovery: $component =="
      if ! deploy_component "$component"; then
        echo "FAILED: $component" >&2
        failed+=("$component")
      fi
    done
    if [ "${#failed[@]}" -gt 0 ]; then
      echo "recovery: failed components: ${failed[*]}" >&2
      exit 1
    fi
    ;;
  stack|download|plex|dns|ai|comfyui|tdarr|audiomuse|hermes|ids|i2p|home)
    deploy_component "$1"
    ;;
  *)
    echo "Usage: $0 {configured|recovery|stack|download|plex|dns|ai|comfyui|tdarr|audiomuse|hermes|ids|i2p|home}" >&2
    exit 1
    ;;
esac
