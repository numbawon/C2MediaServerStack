#!/usr/bin/env bash
# Install the systemd units for wherever this copy of the repo actually is.
#
# The files in systemd/ say /home/youruser/C2MediaServerStack. This swaps in
# the real folder and user, installs them and turns them on, so the repo can
# live anywhere and be called anything.
#
#   ./scripts/install-units.sh              # every scheduled job
#   ./scripts/install-units.sh recovery     # just the named ones
#   ./scripts/install-units.sh --to <dir>   # write the files there and stop
#
# Names are with or without "mediastack-". Jobs for hardware you have not
# configured (router, filtering bridge) are skipped unless named. Run as your
# normal user, not with sudo: it asks for sudo itself, and the units are set
# up for whoever runs it. Safe to re-run, and needed after moving the folder.
set -euo pipefail

TO=""
names=()
while [ $# -gt 0 ]; do
  case "$1" in
    --to) TO="$(realpath -m "${2:?--to needs a folder}")"; shift 2 ;;
    -*) echo "Usage: $0 [--to <dir>] [name...]" >&2; exit 64 ;;
    *) names+=("$1"); shift ;;
  esac
done

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="$(pwd -P)"
RUN_USER="$(id -un)"

if [ "$RUN_USER" = root ]; then
  echo "Run this as your normal user; it uses sudo where it needs to." >&2
  exit 1
fi
if [[ ! "$ROOT" =~ ^[A-Za-z0-9._/-]+$ ]]; then
  echo "systemd units cannot safely hold this path: $ROOT" >&2
  echo "Move the repo somewhere without spaces or special characters." >&2
  exit 1
fi
if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi

if [ "${#names[@]}" -eq 0 ]; then
  for t in systemd/mediastack-*.timer; do
    name="$(basename "$t" .timer)"
    case "$name" in
      *-bridge-*) [ -n "${COMMON_BRIDGE_HOST:-}" ] || { echo "skip: $name (no COMMON_BRIDGE_HOST)"; continue; } ;;
      *-difm-grab) { [ -n "${DIFM_AUDIO_TOKEN:-}${DIFM_SESSION_KEY:-}" ] && [ -n "${DIFM_CHANNELS:-}" ]; } || { echo "skip: $name (no DIFM_AUDIO_TOKEN or DIFM_CHANNELS)"; continue; } ;;
      *-router-*) [ -n "${COMMON_LAN_ROUTER:-}" ] || { echo "skip: $name (no COMMON_LAN_ROUTER)"; continue; } ;;
    esac
    names+=("$name")
  done
fi

render() {
  sed -e "s|/home/youruser/C2MediaServerStack|$ROOT|g" \
      -e "s|^User=youruser\$|User=$RUN_USER|" "$1"
}

staging="${TO:-$(mktemp -d)}"
mkdir -p "$staging"
[ -n "$TO" ] || trap 'rm -rf "$staging"' EXIT

enable=()
for name in "${names[@]}"; do
  [ -f "systemd/$name.service" ] || name="mediastack-${name#mediastack-}"
  if [ ! -f "systemd/$name.service" ]; then
    echo "No such unit: $name" >&2
    exit 1
  fi
  render "systemd/$name.service" > "$staging/$name.service"
  if [ -f "systemd/$name.timer" ]; then
    render "systemd/$name.timer" > "$staging/$name.timer"
    enable+=("$name.timer")
  else
    enable+=("$name.service")
  fi
done

if [ -n "$TO" ]; then
  echo "Wrote $(find "$staging" -type f | wc -l) file(s) to $staging. Nothing installed."
  exit 0
fi

sudo install -m 644 "$staging"/* /etc/systemd/system/
sudo systemctl daemon-reload
for unit in "${enable[@]}"; do
  # Timers start now. Other services are only enabled for the next boot.
  case "$unit" in
    *.timer) sudo systemctl enable --now "$unit" ;;
    *) sudo systemctl enable "$unit" ;;
  esac
done
./scripts/check-unit-paths.sh
