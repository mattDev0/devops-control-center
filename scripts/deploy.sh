#!/bin/bash
set -e

# The caller (CI) passes the commit to deploy. Capture it before sourcing .env,
# which may carry a stale COMMIT_SHA from a previous deploy and would otherwise
# silently overwrite it.
_incoming_sha="${COMMIT_SHA:-}"

# Fail closed: load .env if present, and refuse to deploy without required secrets
if [ -f /opt/devops-control-center/.env ]; then
  set -a; . /opt/devops-control-center/.env; set +a
fi

# Incoming value wins; .env is only a fallback for manual runs.
COMMIT_SHA="${_incoming_sha:-${COMMIT_SHA:-}}"
export COMMIT_SHA

: "${JWT_SECRET:?JWT_SECRET is not set - refusing to deploy}"
: "${ADMIN_PASSWORD:?ADMIN_PASSWORD is not set - refusing to deploy}"
: "${AGENT_SECRET_KEY:?AGENT_SECRET_KEY is not set - refusing to deploy}"
: "${GRAFANA_ADMIN_PASSWORD:?GRAFANA_ADMIN_PASSWORD is not set - refusing to deploy}"
: "${SPOTIFY_SERVICE_KEY:?SPOTIFY_SERVICE_KEY is not set - refusing to deploy}"
: "${COMMIT_SHA:?COMMIT_SHA is not set - refusing to deploy}"

echo "Starting deployment of ${COMMIT_SHA:-<unset>}"

# Navigate to devops-control-center directory
cd /opt/devops-control-center

# --- Stage 1: sync the checkout, then re-exec ------------------------------
# This script updates its own file via "git reset --hard". Bash reads a script
# incrementally by byte offset, so continuing after the swap would execute a
# mixture of the old and new file. Sync first, then re-exec the fresh copy and
# skip straight to stage 2.
if [ "${DCC_DEPLOY_STAGE:-sync}" = "sync" ]; then
  # The repository is public, so a token is optional. Use it when supplied so
  # this still works if the repository is ever made private.
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    git remote set-url origin "https://x-access-token:${GITHUB_TOKEN}@github.com/mattDev0/devops-control-center.git"
  else
    git remote set-url origin "https://github.com/mattDev0/devops-control-center.git"
  fi

  # Check out the commit whose images are being deployed, not whatever main is
  # now: main may have moved on while this commit's images were being built.
  . scripts/sync-checkout.sh
  if ! sync_checkout "$COMMIT_SHA"; then
    git remote set-url origin "https://github.com/mattDev0/devops-control-center.git"
    exit 1
  fi

  # Never leave a token sitting in .git/config
  git remote set-url origin "https://github.com/mattDev0/devops-control-center.git"

  chmod +x scripts/*.sh

  echo "Checkout synced; re-executing the updated deploy script."
  export DCC_DEPLOY_STAGE=run
  exec bash scripts/deploy.sh
fi

# --- Stage 2: deploy the synced checkout -----------------------------------
if [ "$(git rev-parse HEAD)" != "$COMMIT_SHA" ]; then
  echo "Refusing to deploy: checkout is at $(git rev-parse HEAD), images are for $COMMIT_SHA" >&2
  exit 1
fi
# GHCR images for this repository are public; authenticate only if we can.
if [ -n "${GITHUB_TOKEN:-}" ] && [ -n "${GITHUB_ACTOR:-}" ]; then
  echo "Logging in to GitHub Container Registry..."
  echo "${GITHUB_TOKEN}" | docker login ghcr.io -u "${GITHUB_ACTOR}" --password-stdin
else
  echo "No GITHUB_TOKEN supplied; pulling anonymously."
fi

# Check that each service image was signed by this repository's Deploy workflow
# on main for this exact commit, and point Compose at the verified digests
# instead of the tags. DCC_IMAGE_VERIFY (enforce|warn, from .env) decides
# whether a failed check stops the deploy.
. scripts/verify-images.sh
dcc_services="devops-agent devops-spotify devops-orchestrator devops-frontend"
echo "Verifying image signatures (DCC_IMAGE_VERIFY=${DCC_IMAGE_VERIFY:-enforce})..."
# shellcheck disable=SC2086
verify_images "$COMMIT_SHA" $dcc_services

# Compose recreates a container only when its own definition changes, not
# when the contents of a bind-mounted config file do. The Caddyfile and
# prometheus.yml are single-file mounts that keep the old file after a
# checkout, and Grafana reads provisioning only at startup. Hash each
# service's config into a label so changing it recreates that service.
config_hash() {
  find "$@" -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16
}
CADDY_CONFIG_HASH="$(config_hash Caddyfile)"
PROMETHEUS_CONFIG_HASH="$(config_hash infrastructure/monitoring/prometheus)"
GRAFANA_CONFIG_HASH="$(config_hash infrastructure/monitoring/grafana)"
export CADDY_CONFIG_HASH PROMETHEUS_CONFIG_HASH GRAFANA_CONFIG_HASH

echo "Pulling latest Docker images..."
COMMIT_SHA="${COMMIT_SHA}" docker compose -f docker-compose.yml -f docker-compose.prod.yml pull
# shellcheck disable=SC2086
tag_verified_images "$COMMIT_SHA" $dcc_services

echo "Updating containers..."
COMMIT_SHA="${COMMIT_SHA}" docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d

echo "Running post-deploy health check..."
bash scripts/health-check.sh

# GF_SECURITY_ADMIN_PASSWORD only sets the admin password when grafana.db is
# first created. Re-apply it via the CLI so existing volumes and password
# rotations take effect without exposing the secret in process arguments.
echo "Syncing Grafana admin password..."
printf '%s\n' "${GRAFANA_ADMIN_PASSWORD}" | docker exec -i devops-grafana grafana cli admin reset-admin-password --password-from-stdin >/dev/null

echo "Cleaning up old service images (keeping active and last 2 SHA tags per service)..."
for service in devops-agent devops-spotify devops-orchestrator devops-frontend; do
  repo="ghcr.io/mattdev0/devops-control-center/${service}"
  docker image ls "$repo" --format '{{.Repository}}:{{.Tag}}' \
    | grep -E ':[0-9a-f]{40}$' \
    | grep -vF ":${COMMIT_SHA}" \
    | tail -n +3 \
    | xargs -r docker image rm -f
done
docker image prune -f

echo "Docker Compose deployment successfully executed!"
