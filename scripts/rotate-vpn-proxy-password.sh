#!/usr/bin/env bash
# Changes the VPN proxy password and hands the new one to everything that
# holds a copy, without it ever appearing on screen.
#
#   ./scripts/rotate-vpn-proxy-password.sh           # rotate, then prove it
#   ./scripts/rotate-vpn-proxy-password.sh --prove   # only the proof, against the
#                                                    # old password left in
#                                                    # secrets/.httpproxy_password.prev
#
# Who holds it: secrets/httpproxy_password.txt (read by vpn-client and
# vpn-proxy at start), the Swarm secret httpproxy_password_v2 (ByParr), and
# the private browsers' Squid peer file on their node. Swarm secrets cannot
# be edited, so ByParr is moved to a temporary _v3 while _v2 is replaced.
#
# The VPN container is recreated, so downloads pause for a minute or two.
# The old password is kept in secrets/.httpproxy_password.prev until the new
# one has been proven, then deleted. Any app that still holds the old value
# is listed by file name at the end (values are never printed).
#
# A failed proof does NOT put the old password back: by then the new one is
# already live in the containers, and a file that disagrees with them would
# break the next restart. Fix the cause and run again with --prove.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
set -a; . ./.env; set +a
umask 077

SECRET=secrets/httpproxy_password.txt
PREV=secrets/.httpproxy_password.prev
USER_FILE=secrets/httpproxy_user.txt
[ -f "$SECRET" ] && [ -f "$USER_FILE" ] || { echo "missing $SECRET or $USER_FILE" >&2; exit 1; }

if [ "${1:-}" != "--prove" ]; then
  echo "== new password"
  cp -p "$SECRET" "$PREV"
  # Letters and digits only: Squid's login= option cannot take most symbols unescaped.
  python3 -c 'import secrets, string; print("".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(40)), end="")' > "$SECRET.new"
  [ "$(wc -c < "$SECRET.new")" -eq 40 ] || { rm -f "$SECRET.new" "$PREV"; echo "could not generate a password" >&2; exit 1; }
  mv "$SECRET.new" "$SECRET"

  echo "== VPN and proxy containers"
  docker compose -f docker-compose.download.yml up -d --force-recreate vpn-client vpn-proxy >/dev/null
  ./scripts/deploy.sh download >/dev/null

  echo "== ByParr (Swarm secret)"
  if docker service inspect mediastack_byparr >/dev/null 2>&1; then
    docker secret rm httpproxy_password_v3 >/dev/null 2>&1 || true
    docker secret create httpproxy_password_v3 "$SECRET" >/dev/null
    docker service update --quiet \
      --secret-rm httpproxy_password_v2 \
      --secret-add source=httpproxy_password_v3,target=httpproxy_password_v2 mediastack_byparr >/dev/null
    docker secret rm httpproxy_password_v2 >/dev/null
    docker secret create httpproxy_password_v2 "$SECRET" >/dev/null
    docker service update --quiet \
      --secret-rm httpproxy_password_v3 \
      --secret-add source=httpproxy_password_v2,target=httpproxy_password_v2 mediastack_byparr >/dev/null
    docker secret rm httpproxy_password_v3 >/dev/null
  fi

  echo "== private browsers"
  python3 scripts/sync-private-browsers.py --apply >/dev/null
  if [ -n "${BROWSER_NODE_SSH:-}" ]; then
    ssh -o BatchMode=yes -o ConnectTimeout=5 "$BROWSER_NODE_SSH" 'docker restart browser-egress' >/dev/null
  fi
  sleep 20
fi

[ -f "$PREV" ] || { echo "no $PREV to compare against" >&2; exit 1; }
echo "== proving it"
proxy_user=$(cat "$USER_FILE")
try_login() {  # $1 = password file. Prints "<final status>/<proxy's answer to CONNECT>".
  # A refused login shows as 000/401 or 000/407: curl never gets past the tunnel.
  printf 'proxy-user = "%s:%s"\n' "$proxy_user" "$(cat "$1")" |
    curl -s -m 15 -o /dev/null -w '%{http_code}/%{http_connect}' -K - -x "http://${COMMON_LAN_IP}:8888" https://api.ipify.org || true
}
new_status=$(try_login "$SECRET")
old_status=$(try_login "$PREV")
echo "  new password: $new_status (want 200/200)"
echo "  old password: $old_status (want 000/401 or 000/407)"
via_forwarder=$(docker run --rm --network edge python:3-alpine python -c '
import urllib.request as u
try:
    h = u.ProxyHandler({"https": "http://vpn-proxy:3128", "http": "http://vpn-proxy:3128"})
    print(u.build_opener(h).open("https://api.ipify.org", timeout=15).status)
except Exception as e:
    print(getattr(e, "code", "error"))' || true)
echo "  through vpn-proxy (no login): $via_forwarder (want 200)"
refused=false; [ "$old_status" = 000/401 ] || [ "$old_status" = 000/407 ] && refused=true
if [ "$new_status" != 200/200 ] || ! $refused || [ "$via_forwarder" != 200 ]; then
  echo "proof failed; the new password is live, the old one is kept in $PREV" >&2
  exit 1
fi
./scripts/check-shared-secrets.sh >/dev/null && echo "  copies agree: ok"

echo "== anything else still holding the old password?"
holders=$(grep -rIlF -- "$(cat "$PREV")" . /mnt/Media/.appdata 2>/dev/null | grep -vF "$PREV" || true)
if [ -n "$holders" ]; then
  echo "  these files still contain it (change the app, or leave old backups to age out):"
  echo "$holders" | sed 's/^/    /'
else
  echo "  none"
fi

rm -f "$PREV"
echo "done. The new password is in $SECRET (mode 600); it was not printed."
