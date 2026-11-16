#!/usr/bin/env bash
# Wires Mattermost Team Edition to Authentik for login.
#
# Team Edition has no generic OIDC, only GitLab OAuth with configurable
# endpoints, so Authentik stands in for GitLab. That works because Mattermost
# only asks the "user API" for id, username, email and name: this script makes
# a scope mapping that returns those, an OAuth2 provider with Mattermost's two
# GitLab callback URLs, and an application. Idempotent: re-running repairs
# the app in place and keeps the existing client id and secret.
#
# The client id and secret are written straight into .env (and never
# printed), where docker-stack.yml reads them. Redeploy the stack after the
# first run:  ./scripts/deploy.sh stack
#
#   ./scripts/authentik-mattermost-app.sh [-DryRun]
#
# Every Authentik user needs an email address: Mattermost refuses an account
# without one.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    -WhatIf|--whatif|-DryRun|--dry-run) DRY_RUN=true ;;
    *) echo "Usage: $0 [-DryRun]" >&2; exit 1 ;;
  esac
done

set -a; . ./.env; set +a
: "${COMMON_DOMAIN:?COMMON_DOMAIN is not set in .env}"

worker=$(docker ps -q -f name=mediastack_authentik-worker | head -1)
if [ -z "$worker" ]; then
  echo "authentik worker container is not running" >&2
  exit 1
fi

# RES lines are shown; ENV lines carry the secret and go to .env only.
result=$(docker exec -i -e AK_DOMAIN="$COMMON_DOMAIN" -e AK_DRY_RUN="$DRY_RUN" \
  "$worker" ak shell 2>&1 <<'PY' | grep -E '^(RES|ENV) ' || true
import os
from authentik.core.models import Application
from authentik.flows.models import Flow
from authentik.providers.oauth2.models import (
    OAuth2Provider, RedirectURI, RedirectURIMatchingMode, ScopeMapping,
)

domain = os.environ["AK_DOMAIN"]
dry = os.environ["AK_DRY_RUN"] == "true"
base = "https://chat." + domain
slug = "mattermost"

def out(m):
    print("RES " + m)

EXPR = '''username = request.user.username
return {
    "id": request.user.pk,
    "login": username,
    "preferred_username": username,
    "username": username,
    "email": request.user.email,
    "name": request.user.name or username,
}
'''

existing = Application.objects.filter(slug=slug).first()
out("%s %s -> %s" % ("would update" if dry and existing else
                     "would create" if dry else
                     "updating" if existing else "creating", slug, base))
if dry:
    raise SystemExit(0)

mapping, _ = ScopeMapping.objects.update_or_create(
    name="mattermost-read-user",
    defaults=dict(scope_name="read_user", expression=EXPR))
openid = ScopeMapping.objects.get(
    name="authentik default OAuth Mapping: OpenID 'openid'")

authz = Flow.objects.get(slug="default-provider-authorization-implicit-consent")
invalid = Flow.objects.get(slug="default-provider-invalidation-flow")

provider = OAuth2Provider.objects.filter(name=slug).first()
fresh = provider is None
if fresh:
    provider = OAuth2Provider(name=slug)
provider.authorization_flow = authz
provider.invalidation_flow = invalid
provider.client_type = "confidential"
# Providers made in `ak shell` come out with NO grant types, and Authentik
# then rejects every login with "Invalid grant_type for provider", which
# Mattermost reports as "did not provide an authorization code".
provider.grant_types = ["authorization_code"]
provider.redirect_uris = [
    RedirectURI(RedirectURIMatchingMode.STRICT, base + "/login/gitlab/complete"),
    RedirectURI(RedirectURIMatchingMode.STRICT, base + "/signup/gitlab/complete"),
]
provider.save()
provider.property_mappings.set([openid, mapping])
provider.save()

Application.objects.update_or_create(
    slug=slug, defaults=dict(name="Mattermost", provider=provider))

print("ENV MATTERMOST_OIDC_CLIENT_ID=" + provider.client_id)
print("ENV MATTERMOST_OIDC_CLIENT_SECRET=" + provider.client_secret)
out("done: %s (redirect URIs %d, scopes %d)" % (
    slug, len(provider.redirect_uris), provider.property_mappings.count()))
PY
)

printf '%s\n' "$result" | sed -n 's/^RES //p'

if [ "$DRY_RUN" = false ]; then
  for key in MATTERMOST_OIDC_CLIENT_ID MATTERMOST_OIDC_CLIENT_SECRET; do
    val=$(printf '%s\n' "$result" | sed -n "s/^ENV ${key}=//p" | head -1)
    [ -n "$val" ] || { echo "no value returned for ${key}" >&2; exit 1; }
    if grep -q "^${key}=" .env; then
      sed -i "s|^${key}=.*|${key}=${val}|" .env
    else
      printf '%s=%s\n' "$key" "$val" >> .env
    fi
  done
  echo "Wrote the client id and secret to .env."
fi
