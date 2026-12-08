#!/bin/bash
# Verify that the service images for a commit were built and signed by this
# repository's Deploy workflow on main, for that exact commit, and pin Compose
# to the verified digests.
#
# Source this file, then run:
#   verify_images <40-char commit SHA> <service>...
#   (docker compose pull)
#   tag_verified_images <40-char commit SHA> <service>...
#
# DCC_IMAGE_VERIFY selects what happens when a check fails:
#   enforce  (default) refuse to deploy (return 1) before anything is pulled
#   warn     print a warning and deploy anyway (by digest when one resolved).
#            Set it in .env only as a temporary escape hatch, for example
#            while Sigstore's public services are unreachable.

DCC_IMAGE_REGISTRY="${DCC_IMAGE_REGISTRY:-ghcr.io/mattdev0/devops-control-center}"
DCC_SIGNER_IDENTITY="https://github.com/mattDev0/devops-control-center/.github/workflows/deploy-compose.yml@refs/heads/main"
DCC_SIGNER_ISSUER="https://token.actions.githubusercontent.com"

# The Compose variable that carries each service's image reference.
_dcc_image_var() {
  case "$1" in
    devops-agent) echo DEVOPS_AGENT_IMAGE ;;
    devops-spotify) echo DEVOPS_SPOTIFY_IMAGE ;;
    devops-orchestrator) echo DEVOPS_ORCHESTRATOR_IMAGE ;;
    devops-frontend) echo DEVOPS_FRONTEND_IMAGE ;;
    *) return 1 ;;
  esac
}

verify_images() {
  local sha="${1:-}"
  shift || true
  local mode="${DCC_IMAGE_VERIFY:-enforce}"

  case "$mode" in
    enforce|warn) ;;
    *)
      echo "Refusing to deploy: DCC_IMAGE_VERIFY must be 'enforce' or 'warn', got '$mode'" >&2
      return 1
      ;;
  esac
  if ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Refusing to deploy: '$sha' is not a full 40-character commit SHA" >&2
    return 1
  fi

  local have_cosign=1
  command -v cosign >/dev/null 2>&1 || have_cosign=0

  local failures=0 service var repo digest err
  for service in "$@"; do
    if ! var=$(_dcc_image_var "$service"); then
      echo "Refusing to deploy: unknown service '$service'" >&2
      return 1
    fi
    repo="${DCC_IMAGE_REGISTRY}/${service}"

    # Resolve the tag to the digest the registry serves now. Everything after
    # this point (signature check, pull, run) uses that digest, never the tag.
    digest=$(docker buildx imagetools inspect "${repo}:${sha}" --format '{{.Manifest.Digest}}' 2>/dev/null) || digest=""
    if ! [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      echo "WARNING: could not resolve ${repo}:${sha} to a digest" >&2
      failures=$((failures + 1))
      continue
    fi

    if [ "$have_cosign" -eq 0 ]; then
      echo "WARNING: cosign is not installed; ${service} ${digest} not verified" >&2
      failures=$((failures + 1))
    elif err=$(cosign verify \
        --certificate-identity "$DCC_SIGNER_IDENTITY" \
        --certificate-oidc-issuer "$DCC_SIGNER_ISSUER" \
        --certificate-github-workflow-sha "$sha" \
        "${repo}@${digest}" 2>&1 >/dev/null); then
      echo "verified ${service} ${digest}"
    else
      echo "WARNING: signature check failed for ${service} ${digest}" >&2
      printf '%s\n' "$err" | tail -n 3 >&2
      failures=$((failures + 1))
    fi

    export "${var}=${repo}@${digest}"
  done

  if [ "$failures" -gt 0 ]; then
    if [ "$mode" = "enforce" ]; then
      echo "Refusing to deploy: ${failures} image(s) failed verification (DCC_IMAGE_VERIFY=enforce)" >&2
      return 1
    fi
    echo "WARNING: deploying with ${failures} unverified image(s) (DCC_IMAGE_VERIFY=warn)" >&2
  fi
  return 0
}

# Images pulled by digest carry no tag. Tag them with the commit SHA so the
# image cleanup in deploy.sh still recognises and keeps recent deploys.
tag_verified_images() {
  local sha="$1"
  shift
  local service var ref
  for service in "$@"; do
    var=$(_dcc_image_var "$service") || return 1
    ref="${!var:-}"
    if [ -n "$ref" ]; then
      docker tag "$ref" "${DCC_IMAGE_REGISTRY}/${service}:${sha}" || return 1
    fi
  done
}
