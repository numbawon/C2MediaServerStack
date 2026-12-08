#!/usr/bin/env bash
# Creates every secret the stack needs. Run before the first deploy, and any
# time again: anything that already exists is left exactly as it is, and you
# are only asked for what is missing.
#
#   ./scripts/init-secrets.sh           # create what is missing
#   ./scripts/init-secrets.sh --check   # list what exists, change nothing
#
# - Swarm secrets (docker secret create) back the services in docker-stack.yml.
# - Local files under ./secrets/ (git-ignored, chmod 600) back the standalone
#   compose stacks, which are intentionally not swarm services, and keep a
#   readable copy of the generated values you need to type in somewhere else.
#
# Some values only exist once an app is running (an Authentik client secret,
# a Crafty API token). The stack will not deploy without the secret, so a
# blank answer stores a random placeholder to replace later. The summary at
# the end says which.
#
# To rotate one: remove it from its services, delete it, delete its file under
# secrets/ if it has one, then re-run this script and redeploy.
#
# Nothing here echoes a real secret value to stdout or a log.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

if [ "$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)" != "active" ]; then
  echo "This node is not in an active Swarm. Run ./scripts/bootstrap.sh first." >&2
  exit 1
fi

# Every secret docker-stack.yml declares, read from the file itself so this
# list cannot fall behind it.
stack_secrets() {
  awk '/^secrets:/{s=1;next} /^[A-Za-z]/{s=0} s && /^  [A-Za-z0-9_]+:/{sub(":.*","",$1); print $1}' docker-stack.yml
}

has_secret() { docker secret inspect "$1" >/dev/null 2>&1; }

if [ "${1:-}" = "--check" ]; then
  missing=0
  for name in $(stack_secrets); do
    if has_secret "$name"; then
      echo "ok       $name"
    else
      echo "MISSING  $name"
      missing=$((missing + 1))
    fi
  done
  echo "$missing missing"
  [ "$missing" -eq 0 ]
  exit
elif [ -n "${1:-}" ]; then
  echo "Usage: $0 [--check]" >&2
  exit 64
fi

placeholders=()
todo=()
skipped=()

umask 077
mkdir -p secrets
chmod 700 secrets

create_swarm_secret() {
  local name="$1" value="$2"
  if has_secret "$name"; then
    echo "exists:  $name"
  else
    printf '%s' "$value" | docker secret create "$name" - >/dev/null
    echo "created: $name"
  fi
}

write_local_secret() {
  local file="$1" value="$2"
  printf '%s' "$value" > "secrets/$file"
  chmod 600 "secrets/$file"
  echo "wrote:   secrets/$file"
}

# Prints the file's value, creating it from $2 only when it does not exist.
read_or_create_local_secret() {
  local file="$1" value="$2"
  if [ -f "secrets/$file" ]; then
    cat "secrets/$file"
  else
    write_local_secret "$file" "$value" >&2
    printf '%s' "$value"
  fi
}

random_password() {
  # openssl's base64 encoder wraps output at 64 chars; command substitution
  # only strips a *trailing* newline, so strip them all.
  openssl rand -base64 "${1:-24}" | tr -d '\n'
}

# A secret only you can supply. Blank skips it, so a later run asks again.
prompt_swarm_secret() {
  local name="$1" prompt="$2" value
  if has_secret "$name"; then echo "exists:  $name"; return; fi
  read -rsp "$prompt: " value; echo
  if [ -z "$value" ]; then
    skipped+=("$name")
    return
  fi
  create_swarm_secret "$name" "$value"
}

# A secret that comes from an app which may not be running yet.
later_swarm_secret() {
  local name="$1" prompt="$2" value
  if has_secret "$name"; then echo "exists:  $name"; return; fi
  read -rsp "$prompt (Enter if you do not have it yet): " value; echo
  if [ -z "$value" ]; then
    value="$(openssl rand -hex 32)"
    placeholders+=("$name")
  fi
  create_swarm_secret "$name" "$value"
}

echo "== Generated automatically =="
create_swarm_secret postgres_password        "$(random_password)"
create_swarm_secret redis_password           "$(random_password)"
create_swarm_secret grafana_admin_password   "$(random_password)"
create_swarm_secret authentik_secret_key     "$(random_password 60)"
# Yuvomi's docs call for hex specifically.
create_swarm_secret yuvomi_session_secret    "$(openssl rand -hex 32)"
create_swarm_secret yuvomi_db_encryption_key "$(openssl rand -hex 32)"

# Credentials for gluetun's LAN HTTP proxy. The file copies are what gluetun
# reads; the Swarm copies must match them (check-shared-secrets.sh).
httpproxy_user="$(read_or_create_local_secret httpproxy_user.txt "proxy")"
httpproxy_password="$(read_or_create_local_secret httpproxy_password.txt "$(random_password)")"
create_swarm_secret httpproxy_user "$httpproxy_user"
create_swarm_secret httpproxy_password_v2 "$httpproxy_password"
unset httpproxy_user httpproxy_password

# Vaultwarden stores an Argon2id hash; you log in to /admin with the token
# itself, which is kept in the file.
if ! has_secret vaultwarden_admin_token_v2; then
  if command -v argon2 >/dev/null; then
    token="$(read_or_create_local_secret vaultwarden_admin_token.txt "$(random_password 36)")"
    hash="$(printf '%s' "$token" | argon2 "$(openssl rand -base64 32)" -e -id -k 65540 -t 3 -p 4)"
    create_swarm_secret vaultwarden_admin_token_v2 "$hash"
    unset token hash
  else
    echo "The 'argon2' command is missing (install the argon2 package)." >&2
    skipped+=(vaultwarden_admin_token_v2)
  fi
else
  echo "exists:  vaultwarden_admin_token_v2"
fi

create_swarm_secret minecraft_relay_token "$(openssl rand -hex 32)"

if ! has_secret navidrome_tidarr_password; then
  create_swarm_secret navidrome_tidarr_password \
    "$(read_or_create_local_secret navidrome_tidarr_password.txt "$(random_password)")"
  todo+=("Navidrome: create an admin user 'tidarr' with the password in secrets/navidrome_tidarr_password.txt")
else
  echo "exists:  navidrome_tidarr_password"
fi

if ! has_secret crowdsec_bouncer_key_v3; then
  create_swarm_secret crowdsec_bouncer_key_v3 \
    "$(read_or_create_local_secret crowdsec_bouncer_key.txt "$(openssl rand -hex 32)")"
  todo+=("CrowdSec, after deploying ids: docker exec crowdsec cscli bouncers add traefik --key \"\$(cat secrets/crowdsec_bouncer_key.txt)\"")
else
  echo "exists:  crowdsec_bouncer_key_v3"
fi

if ! has_secret minecraft_router_key; then
  [ -f secrets/minecraft_router_key ] ||
    ssh-keygen -q -t ed25519 -N '' -C minecraft-router-relay -f secrets/minecraft_router_key
  docker secret create minecraft_router_key secrets/minecraft_router_key >/dev/null
  echo "created: minecraft_router_key"
  todo+=("Router: add secrets/minecraft_router_key.pub to authorized_keys, restricted to router/minecraft-port-toggle.sh")
else
  echo "exists:  minecraft_router_key"
fi

# init-ntfy.sh replaces this with a real token once ntfy is running.
if ! has_secret ntfy_relay_token; then
  create_swarm_secret ntfy_relay_token "$(openssl rand -hex 32)"
  todo+=("Notifications, after deploying: ./scripts/init-ntfy.sh")
else
  echo "exists:  ntfy_relay_token"
fi

# AudioMuse-AI reads these from an env file. Kept on reruns: Postgres only
# reads POSTGRES_PASSWORD when it first creates the data directory.
if [ ! -f secrets/audiomuse.env ]; then
  write_local_secret audiomuse.env "$(printf 'POSTGRES_PASSWORD=%s\nJWT_SECRET=%s\n' \
    "$(random_password | tr -d '/+=')" "$(random_password 48 | tr -d '/+=')")"
fi

echo
echo "== Values only you can supply (blank skips) =="
prompt_swarm_secret cloudflare_tunnel_token "Cloudflare Tunnel token"
prompt_swarm_secret cloudflare_dns_token    "Cloudflare API token (Zone:Read + DNS:Edit, for certificates)"

# gluetun connects to NordVPN over WireGuard, so it needs the NordLynx
# private key (NordVPN's manual-setup page), not an account token.
if [ -s secrets/nordlynx_private_key.txt ]; then
  echo "exists:  secrets/nordlynx_private_key.txt"
else
  read -rsp "NordVPN WireGuard (NordLynx) private key: " value; echo
  if [ -n "$value" ]; then
    write_local_secret nordlynx_private_key.txt "$value"
  else
    skipped+=("secrets/nordlynx_private_key.txt")
  fi
fi

# Only used the first time Plex starts. The compose file needs the file to
# exist, so a blank answer writes an empty one.
if [ -f secrets/plex_claim.txt ]; then
  echo "exists:  secrets/plex_claim.txt"
else
  echo "Plex claim tokens come from https://plex.tv/claim and expire after about 4 minutes."
  read -rp "Plex claim token (Enter if Plex is already set up): " value
  write_local_secret plex_claim.txt "$value"
fi

echo
echo "== Values from apps (Enter stores a placeholder) =="
later_swarm_secret vaultwarden_sso_client_secret "Client secret of the 'Vaultwarden OIDC' provider in Authentik"
later_swarm_secret yuvomi_oidc_client_secret_v2  "Client secret of the 'Yuvomi OIDC' provider in Authentik"
later_swarm_secret crafty_api_token              "Crafty API token (low-privilege user)"
unset value

echo
if [ "${#todo[@]}" -gt 0 ]; then
  echo "== Still to do =="
  printf -- '- %s\n' "${todo[@]}"
fi
if [ "${#placeholders[@]}" -gt 0 ]; then
  echo "== Placeholders to replace once the app is running =="
  for name in "${placeholders[@]}"; do
    echo "- $name:"
    echo "    docker service update --secret-rm $name <service>"
    echo "    docker secret rm $name"
    echo "    ./scripts/init-secrets.sh && ./scripts/deploy.sh stack"
  done
fi

missing=0
for name in $(stack_secrets); do
  has_secret "$name" || { echo "STILL MISSING: $name" >&2; missing=1; }
done
if [ "${#skipped[@]}" -gt 0 ]; then
  echo "Skipped: ${skipped[*]} (re-run to be asked again)" >&2
fi
[ "$missing" -eq 0 ] && echo "All stack secrets exist."
exit "$missing"
