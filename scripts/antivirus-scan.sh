#!/usr/bin/env bash
# antivirus-scan.sh -- ask the virus scanner for a fresh sweep, or ask how it is going.
#
# The antivirus exporter scans the media library with ClamAV on its own
# schedule and publishes the results as metrics. This is the manual lever for
# it, so you do not have to know its container name or state folder.
#
#   scripts/antivirus-scan.sh full     queue a full rescan of everything
#   scripts/antivirus-scan.sh status   print the exporter's current metrics
#
# full:   writes a request file into the exporter's state folder
#         (${COMMON_CONFIG}/antivirus/rescan.request) and force-restarts the
#         exporter service so it starts a cycle straight away. The scanner
#         marks every file as unscanned, deletes the request file and works
#         through the library again. Big files take a long time, so a full
#         pass is slow: watch it with `status`.
# status: reads the exporter's /metrics page from inside its container (the
#         port is not published) and prints it unchanged.
#
# Needs: .env in the repo root (for COMMON_CONFIG) and access to the Docker
# swarm on this host. Run it on the manager. Changes nothing but the request
# file and a restart of the exporter.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

set -a
source .env
set +a

case "${1:-}" in
  full)
    state_dir="${COMMON_CONFIG}/antivirus"
    install -d -m 0750 "$state_dir"
    printf 'requested_at=%(%s)T\n' -1 > "$state_dir/rescan.request"
    docker service update --quiet --force mediastack_antivirus-exporter >/dev/null
    echo "Full antivirus rescan queued; progress: scripts/antivirus-scan.sh status"
    ;;
  status)
    container_id="$(
      docker ps \
        --filter label=com.docker.swarm.service.name=mediastack_antivirus-exporter \
        --quiet |
        head -1
    )"
    if [ -z "$container_id" ]; then
      echo "antivirus-exporter is not running" >&2
      exit 1
    fi
    docker exec "$container_id" python -c \
      "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:9102/metrics').read().decode(), end='')"
    ;;
  *)
    echo "Usage: $0 {full|status}" >&2
    exit 1
    ;;
esac
