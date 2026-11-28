#!/usr/bin/env bash
# Reports whether Traefik/Authentik (the two services deliberately pinned
# instead of floating on :latest -- see docker-stack.yml comments) are
# behind the newest available release, both a newer
# patch within the pinned minor (security fixes land here) and a newer minor. Read-only: never touches the
# stack, just prints findings so a go/no-go call can be made in a
# follow-up conversation (see the accompanying "is-it-new" skill for the
# release-notes/pros-cons half of that). Requires an authenticated `gh`.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Full pin, e.g. 3.7.20 or 2026.8.7. A bare minor pin (3.7) is treated as
# patch 0 so a floating tag still shows what it could be catching up to.
current_traefik="$(grep -oP 'image: traefik:v\K[0-9]+\.[0-9]+(\.[0-9]+)?' docker-stack.yml | head -1)"
current_authentik="$(grep -oP 'goauthentik/server:\K[0-9]+\.[0-9]+(\.[0-9]+)?' docker-stack.yml | head -1)"

minor_of() { echo "$1" | grep -oE '^[0-9]+\.[0-9]+'; }
# Newest tag sharing the pinned minor, from a list of bare versions on stdin.
newest_patch() { grep -E "^${1//./\\.}(\\.[0-9]+)?\$" | sort -V | tail -1; }
# 1 when $1 is strictly older than $2.
older() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }

echo "== Traefik =="
echo "Pinned:  v$current_traefik"
all_traefik="$(gh api repos/traefik/traefik/releases --paginate -q '.[].tag_name' \
  | grep -vE -- '-rc|-beta|-alpha|-ea' | sed 's/^v//' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V -u)"
cur_t_minor="$(minor_of "$current_traefik")"
cur_t_full="$current_traefik"; [[ "$cur_t_full" == *.*.* ]] || cur_t_full="$cur_t_full.0"
patch_traefik="$(echo "$all_traefik" | newest_patch "$cur_t_minor")"
latest_traefik="$(echo "$all_traefik" | tail -1)"
echo "Latest patch in v$cur_t_minor: v$patch_traefik"
echo "Latest overall:       v$latest_traefik"
flag=0
if older "$cur_t_full" "$patch_traefik"; then
  flag=1
  echo "-> PATCH available: v$current_traefik -> v$patch_traefik (check for security fixes)"
  echo "   Release notes: https://github.com/traefik/traefik/releases/tag/v${patch_traefik}"
fi
if [ "$(minor_of "$latest_traefik")" != "$cur_t_minor" ]; then
  flag=1
  echo "-> Newer minor available: v$cur_t_minor -> v$(minor_of "$latest_traefik")"
  echo "   Release notes: https://github.com/traefik/traefik/releases/tag/v$(minor_of "$latest_traefik").0"
fi
[ "$flag" = 0 ] && echo "-> Up to date."

echo
echo "== Authentik =="
echo "Pinned:  $current_authentik"
all_authentik_full="$(gh api repos/goauthentik/authentik/releases --paginate -q '.[].tag_name' \
  | grep -v -- '-rc\|-beta' | sed 's|^version/||;s/-stable$//' | grep -E '^[0-9]{4}\.[0-9]+\.[0-9]+$' | sort -V -u)"
all_authentik="$(echo "$all_authentik_full" | grep -oE '^[0-9]{4}\.[0-9]+' | sort -V -u)"
cur_a_minor="$(minor_of "$current_authentik")"
cur_a_full="$current_authentik"; [[ "$cur_a_full" == *.*.* ]] || cur_a_full="$cur_a_full.0"
patch_authentik="$(echo "$all_authentik_full" | newest_patch "$cur_a_minor")"
latest_authentik="$(echo "$all_authentik" | tail -1)"
echo "Latest patch in $cur_a_minor: $patch_authentik"
echo "Latest minor:         $latest_authentik"
flag=0
if older "$cur_a_full" "$patch_authentik"; then
  flag=1
  echo "-> PATCH available: $current_authentik -> $patch_authentik (a same-minor bump, no hops; check for security backports)"
  echo "   Release notes: https://github.com/goauthentik/authentik/releases/tag/version/${patch_authentik}"
fi
if [ "$cur_a_minor" != "$latest_authentik" ]; then
  flag=1
  echo "-> Behind. Authentik requires sequential major-version upgrades (no skipping)."
  echo "   Hops required, in order:"
  echo "$all_authentik" | sed -n "/^${cur_a_minor//./\\.}\$/,\$p" | tail -n +2 | sed 's/^/     /'
  echo "   Release notes: https://docs.goauthentik.io/releases/<version>/ for each hop above."
fi
[ "$flag" = 0 ] && echo "-> Up to date."
