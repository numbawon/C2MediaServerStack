#!/usr/bin/env bash
# The night shift: brings in the week's image updates while everyone sleeps,
# checks that every app came back, and puts back any that did not.
#
#   ./scripts/night-shift.sh             # what the weekly timer runs
#   ./scripts/night-shift.sh -WhatIf     # show what it would update, change nothing
#
# It is scripts/roll-unpinned.sh --unattended with a before-and-after look
# around it: scripts/status.sh is run first and again after, so a problem the
# update caused shows up as "new" even when old ones are still open. Traefik,
# Authentik, the databases and Pi-hole are never touched (see the exclusion
# lists in roll-unpinned.sh); those you update by hand after reading the
# release notes. The daily 02:00 backup has already run by 04:30.
#
# You hear from it only when something changed: one ntfy note listing what
# was updated, or a high-priority one if anything rolled back, failed, or
# is newly broken. A quiet week sends nothing.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
set -a; . ./.env; set +a
NTFY_TOPIC=${NTFY_TOPIC:-alerts}

if [ "${1:-}" = "-WhatIf" ] || [ "${1:-}" = "--whatif" ]; then
  exec ./scripts/roll-unpinned.sh --unattended -WhatIf
fi

exec 9>/tmp/mediastack-night-shift.lock
flock -n 9 || { echo "another night shift is already running"; exit 0; }

# notify <title> <priority> <tags> <body>: through the ntfy container on the
# edge overlay, with the token alert-relay already holds.
notify() {
  local tk relay traefik
  relay=$(docker ps -qf name=mediastack_alert-relay | head -1)
  traefik=$(docker ps -qf name=mediastack_traefik | head -1)
  [ -n "$relay" ] && [ -n "$traefik" ] || { echo "ntfy unavailable, not notifying"; return 0; }
  tk=$(docker exec "$relay" cat /run/secrets/ntfy_relay_token 2>/dev/null | tr -d '\n')
  [ -n "$tk" ] || { echo "no relay token, not notifying"; return 0; }
  docker exec "$traefik" wget -qO- --timeout=15 \
    --header="Authorization: Bearer $tk" \
    --header="Title: $1" --header="Priority: $2" --header="Tags: $3" \
    ${NTFY_ICON:+--header="Icon: $NTFY_ICON"} \
    --post-data="$4" "http://ntfy:80/$NTFY_TOPIC" >/dev/null 2>&1 \
      && echo "notified: $1" || echo "ntfy publish failed"
}

problems() { ./scripts/status.sh 2>&1 | grep 'PROBLEM' | sed 's/^ *PROBLEM *//' | sort -u; }

echo "== before"
before=$(problems)
echo "${before:-  nothing wrong}"

echo "== updating"
out=$(./scripts/roll-unpinned.sh --unattended 2>&1)
echo "$out"

# Give restarted apps, and the checks that watch them, time to settle.
sleep 120

echo "== after"
after=$(problems)
echo "${after:-  nothing wrong}"
new=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | sed '/^$/d')

names() { printf '%s\n' "$out" | sed -n "s/^$1: *\\([^ ]*\\).*/\\1/p" | sed 's/^mediastack_//' | sort -u | paste -sd, - | sed 's/,/, /g'; }
updated=$(names UPDATING)
rolled=$(names 'ROLLED BACK')
failed=$(names FAILED)
stuck=$(names 'ROLLBACK FAILED')

if [ -z "$stuck" ]; then
  # Rolled-back and replaced layers; the images in use are untouched.
  docker image prune -f >/dev/null 2>&1 || true
fi

body=""
[ -n "$updated" ] && body+="Updated: $updated"$'\n'
[ -n "$rolled" ] && body+="Rolled back (did not come up): $rolled"$'\n'
[ -n "$failed" ] && body+="Failed: $failed"$'\n'
[ -n "$stuck" ] && body+="NEEDS A LOOK, rollback failed: $stuck"$'\n'
[ -n "$new" ] && body+="Newly broken:"$'\n'"$new"$'\n'

if [ -n "$rolled$failed$stuck$new" ]; then
  notify "Night shift: needs attention" high "warning,package" "$body"
elif [ -n "$updated" ]; then
  notify "Night shift: updated" low "package" "$body"
else
  echo "quiet week, nothing to say"
fi
