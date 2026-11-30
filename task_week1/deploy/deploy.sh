#!/usr/bin/env bash
# Brings the app server up to date. Runs ON THE SERVER as root: GitHub Actions calls it through
# SSM after `git pull` (see .github/actions/deploy-to-server), or run it by hand:
#   sudo bash deploy.sh              apply config changes; every app KEEPS the version it runs
#   sudo bash deploy.sh go v1.2.0    switch app "go" to version v1.2.0 (a release, or a rollback to an old one)
# Running it twice is harmless. Which version runs where: grep _TAG .env   History: deploy-history.log
set -euo pipefail
cd "$(dirname "$0")" # the deploy/ folder, wherever the repo is

# 0) Optional: change ONE app's version
APP=${1:-} TAG=${2:-}
if [ -n "$APP" ]; then
  case "$APP" in node|python|go|java|dotnet) ;; *) echo "unknown app: $APP" >&2; exit 1 ;; esac
  # v1.2.3 = a release; a full commit sha is accepted for emergencies (any image CI built)
  if ! [[ "$TAG" =~ ^(v[0-9]+\.[0-9]+\.[0-9]+|[0-9a-f]{40})$ ]]; then
    echo "version must look like v1.2.3, got: '$TAG'" >&2; exit 1
  fi
  VAR="$(echo "$APP" | tr '[:lower:]' '[:upper:]')_TAG" # go -> GO_TAG
  OLD=$(grep -E "^$VAR=" .env | cut -d= -f2- || true)
  # Pull FIRST, with the new version (a variable set for one command beats the one in .env).
  # A version that does not exist in ECR stops the script HERE: nothing changed, the app keeps running.
  env "$VAR=$TAG" docker compose pull "$APP-frontend" "$APP-backend"
  # Remember it in .env: docker compose reads .env by itself, so even a manual "docker compose up -d"
  # keeps this version instead of jumping back to "latest".
  if grep -qE "^$VAR=" .env; then sed -i "s/^$VAR=.*/$VAR=$TAG/" .env; else echo "$VAR=$TAG" >> .env; fi
  echo "$(date -u +%FT%TZ) $APP ${OLD:-latest} -> $TAG" >> deploy-history.log
  echo "$APP: ${OLD:-latest} -> $TAG"
fi

# 1) Pull the image of every app service (names ending in -frontend / -backend) at the version in .env.
#    Pinned versions never change, so this only downloads something for apps still on "latest".
#    Databases and edge use public images with fixed tags, so they are not pulled again.
APP_SERVICES=$(docker compose config --services | grep -E -- '-(frontend|backend)$')
docker compose pull $APP_SERVICES # no quotes: one argument per service name

# 2) Create missing containers, recreate the ones whose image or settings changed, leave the rest.
#    --remove-orphans: also delete containers of services that were REMOVED from docker-compose.yml
#    (the file in git is the truth: what is not in it should not run).
docker compose up -d --remove-orphans

# 3) Edge. compose only compares the LINES of docker-compose.yml, not the content of mounted files,
#    and edge turns its *.template files into the real config only when it starts.
#    So: if any nginx file changed since the last deploy -> test the new config -> restart edge.
HASH=$(find nginx -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
if [ "$HASH" != "$(cat .nginx-hash 2>/dev/null || true)" ]; then
  echo "nginx config changed: testing it in a throw-away edge container"
  # run = one-off container of the edge service (same image, mounts, networks; no published ports).
  # Its start script renders the templates, then `nginx -t` only checks them and exits.
  # If the test fails, set -e stops here and the running edge keeps the old, working config.
  docker compose run --rm --no-deps edge nginx -t
  docker compose restart edge
  echo "$HASH" > .nginx-hash
fi

# 4) Delete images no container uses any more (old versions), so the 20 GB disk does not fill up.
docker image prune -f
docker compose ps
echo "Versions:"; grep -E '^[A-Z]+_TAG=' .env || echo "  (none pinned: every app runs latest)"
