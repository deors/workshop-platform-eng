#!/usr/bin/env bash
# preflight-inputs.sh — fail-fast existence checks for the provisioning
# workflows (P15). Confirms, BEFORE anything is created:
#
#   1. the infrastructure template repo exists and is accessible
#   2. its pinned ref (when provided) resolves to a commit
#   3. the application template repo and ref, likewise (when provided)
#   4. the container image, checked anonymously against its registry: a
#      missing image or tag fails, and so does a private image on a run
#      without registry credentials; with credentials, or when the platform
#      identity pulls it from the cloud's own registry (ACR, ECR), a private
#      image cannot be verified and is reported as a warning
#   5. on runs with an application phase, the platform's NVD_API_KEY secret
#      is configured: it is copied to the new application repository, whose
#      first CI run cannot download the vulnerability data without it
#
# Every check runs; ALL findings are reported together — one ::error:: or
# ::warning:: annotation each plus a table in the job summary — and the
# script exits non-zero if any check failed.
#
# Inputs via environment:
#   INFRA_TEMPLATE_REPO   owner/name                                (required)
#   INFRA_TEMPLATE_REF    git ref pinning it, or empty
#   APP_TEMPLATE_REPO     owner/name, or empty (infra-only run)
#   APP_TEMPLATE_REF      git ref pinning it, or empty
#   CONTAINER_IMAGE_FULL  full image reference incl. registry host  (required)
#   GH_TOKEN              token for the repo checks — the same one the run
#                         uses later, so success here proves accessibility
#   REGISTRY_SECRET       registry credentials reference of the run, or empty;
#                         only whether it is set is used
#   PULL_MODE             'identity' when the platform identity pulls the image
#                         (cloud's own registry, no credentials); otherwise
#                         empty, 'credentials' or 'anonymous'
#   NVD_API_KEY_SET       'true' when the platform's NVD_API_KEY secret is
#                         set (the value itself is never passed here)
#
# Requires: gh, curl, jq (preinstalled on ubuntu-latest runners).

# Deliberately NOT set -e: every check must run so the report is complete.
set -uo pipefail

RESULTS=()   # "status<TAB>check<TAB>detail" rows for the summary table
FAILED=0

note_ok () { RESULTS+=("✅	$1	$2"); echo "ok:   $1 — $2"; }
note_warn () {
  local detail; detail=$(tr '\n' ' ' <<<"$2" | tr '|' '/' | sed 's/ *$//')
  RESULTS+=("⚠️	$1	${detail}")
  echo "::warning::Preflight: $1 — ${detail}"
}
note_fail () {
  # Keep the detail single-line and free of '|' so the summary table renders.
  local detail; detail=$(tr '\n' ' ' <<<"$2" | tr '|' '/' | sed 's/ *$//')
  RESULTS+=("❌	$1	${detail}")
  echo "::error::Preflight: $1 — ${detail}"
  FAILED=1
}

# ── 1+2/3: template repositories and their pinned refs ──────────────────────
check_repo_and_ref () {
  local label="$1" repo="$2" ref="$3" err sha
  if ! err=$(gh api "repos/${repo}" --jq .full_name 2>&1 >/dev/null); then
    if grep -q "HTTP 404" <<<"${err}"; then
      note_fail "${label} repo" "'${repo}' not found, or not accessible with the workflow's token — check the owner/name spelling"
    else
      note_fail "${label} repo" "could not verify '${repo}': ${err}"
    fi
    return   # the ref cannot be checked without the repo
  fi
  note_ok "${label} repo" "'${repo}' exists and is accessible"

  if [[ -n "${ref}" ]]; then
    # commits/<ref> resolves branches, tags and commit SHAs alike.
    if sha=$(gh api "repos/${repo}/commits/${ref}" --jq .sha 2>/dev/null); then
      note_ok "${label} ref" "'${ref}' resolves to ${sha:0:7}"
    else
      note_fail "${label} ref" "'${ref}' does not resolve in '${repo}' — expected an existing tag, branch or commit SHA"
    fi
  fi
}

check_repo_and_ref "infra template" "${INFRA_TEMPLATE_REPO}" "${INFRA_TEMPLATE_REF:-}"

if [[ -n "${APP_TEMPLATE_REPO:-}" ]]; then
  check_repo_and_ref "app template" "${APP_TEMPLATE_REPO}" "${APP_TEMPLATE_REF:-}"
else
  note_ok "app template" "not provided — infra-only run, check skipped"
fi

# ── 4: container image manifest ──────────────────────────────────────────────
# Anonymous only, for every registry: the platform holds no registry
# credentials. The registry's v2 API is queried directly (anonymous bearer
# token when the registry asks for one, then GET the manifest) so the HTTP
# status tells "tag missing" from "authentication required".
# Anonymous answers differ per registry: GHCR refuses the token with 401
# UNAUTHORIZED for a private package and 403 DENIED for a missing one, so a
# GHCR 403 is reported as not found; Docker Hub answers 401 on the manifest for
# both; MCR needs no token and answers 404.
# Sets PROBE (found | not_found | auth_required | error), PROBE_SAID and
# PROBE_HINT (why a refusal reads as not found, or empty).
MANIFEST_ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

registry_said () {  # $1 = response body file; prints "CODE: message" or nothing
  jq -r '.errors[0] | select(.) | "\(.code): \(.message)"' "$1" 2>/dev/null
}

probe_manifest () {
  local host="$1" repo="$2" ref="$3" api="$1" body hdrs code www realm service token tcode
  PROBE=error; PROBE_SAID=""; PROBE_HINT=""
  case "${host}" in
    docker.io|index.docker.io|registry-1.docker.io)
      api=registry-1.docker.io
      [[ "${repo}" == */* ]] || repo="library/${repo}" ;;
  esac
  body="${PROBE_DIR}/body"; hdrs="${PROBE_DIR}/headers"
  local url="https://${api}/v2/${repo}/manifests/${ref}"
  if ! code=$(curl -sS --max-time 20 --retry 2 -o "${body}" -D "${hdrs}" -w '%{http_code}' \
                -H "Accept: ${MANIFEST_ACCEPT}" "${url}" 2>&1); then
    PROBE_SAID="registry unreachable: ${code}"; return
  fi
  www=$(grep -i '^www-authenticate:' "${hdrs}" | tr -d '\r')
  if [[ "${code}" == 401 && "${www}" == *[Bb]earer* ]]; then
    realm=$(sed -n 's/.*realm="\([^"]*\)".*/\1/p' <<<"${www}")
    service=$(sed -n 's/.*service="\([^"]*\)".*/\1/p' <<<"${www}")
    if ! tcode=$(curl -sS --max-time 20 --retry 2 -o "${body}" -w '%{http_code}' -G "${realm}" \
                   --data-urlencode "service=${service}" --data-urlencode "scope=repository:${repo}:pull" 2>&1); then
      PROBE_SAID="token endpoint unreachable: ${tcode}"; return
    fi
    if [[ "${tcode}" != 200 ]]; then
      PROBE_SAID="token refused (HTTP ${tcode}) $(registry_said "${body}")"
      if [[ "${host}" == ghcr.io && "${tcode}" == 403 ]]; then
        PROBE=not_found
        PROBE_HINT="GHCR denies an anonymous token when the repository does not exist or is not visible anonymously"
      elif [[ "${tcode}" == 401 || "${tcode}" == 403 ]]; then
        PROBE=auth_required
      fi
      return
    fi
    token=$(jq -r '.token // .access_token // empty' "${body}" 2>/dev/null)
    [[ -n "${token}" ]] || { PROBE_SAID="token endpoint returned no token"; return; }
    if ! code=$(curl -sS --max-time 20 --retry 2 -o "${body}" -w '%{http_code}' \
                  -H "Accept: ${MANIFEST_ACCEPT}" -H "Authorization: Bearer ${token}" "${url}" 2>&1); then
      PROBE_SAID="registry unreachable: ${code}"; return
    fi
  fi
  PROBE_SAID="HTTP ${code} $(registry_said "${body}")"
  case "${code}" in
    200)     PROBE=found ;;
    404)     PROBE=not_found ;;
    401|403) PROBE=auth_required ;;
  esac
}

PROBE_DIR=$(mktemp -d); trap 'rm -rf "${PROBE_DIR}"' EXIT
IMAGE="${CONTAINER_IMAGE_FULL}"
REGISTRY_HOST="${IMAGE%%/*}"
IMAGE_PATH="${IMAGE#*/}"
if [[ "${IMAGE_PATH}" == *@* ]]; then
  IMAGE_REPO="${IMAGE_PATH%@*}"; IMAGE_REF="${IMAGE_PATH#*@}"
elif [[ "${IMAGE_PATH##*/}" == *:* ]]; then
  IMAGE_REPO="${IMAGE_PATH%:*}"; IMAGE_REF="${IMAGE_PATH##*:}"
else
  IMAGE_REPO="${IMAGE_PATH}"; IMAGE_REF=latest
fi

if ! command -v curl >/dev/null || ! command -v jq >/dev/null; then
  note_fail "container image" "curl or jq not available on this runner — the image check could not run at all (this is a tooling problem, not a verdict on '${IMAGE}')"
else
  probe_manifest "${REGISTRY_HOST}" "${IMAGE_REPO}" "${IMAGE_REF}"
  PULL="${REGISTRY_SECRET:+creds}"
  [[ -z "${PULL}" && "${PULL_MODE:-}" == identity ]] && PULL=identity
  case "${PROBE}:${PULL}" in
    found:)
      note_ok "container image" "'${IMAGE}' manifest found — pullable anonymously" ;;
    found:creds)
      note_ok "container image" "'${IMAGE}' manifest found — the image is public, so the run's registry credentials are not needed to pull it" ;;
    found:identity)
      note_ok "container image" "'${IMAGE}' manifest found — pullable anonymously; the platform identity pulls it" ;;
    not_found:*)
      note_fail "container image" "'${IMAGE}' not found — the registry has no such repository, tag or digest${PROBE_HINT:+ (${PROBE_HINT})}; check the image reference. Registry said: ${PROBE_SAID}" ;;
    auth_required:)
      note_fail "container image" "'${IMAGE}' is not pullable anonymously and the run has no registry credentials — the first deploy could not pull it. Pass the registry credentials for a private image, or check the image reference. Registry said: ${PROBE_SAID}" ;;
    auth_required:creds)
      note_warn "container image" "'${IMAGE}' requires authentication, so preflight could not verify that it exists — the first deploy pulls it with the run's registry credentials and its verify step confirms the pull. Registry said: ${PROBE_SAID}" ;;
    auth_required:identity)
      note_warn "container image" "'${IMAGE}' is pulled with the platform identity; preflight could not verify it exists — the first deploy and its verify step confirm the pull. Registry said: ${PROBE_SAID}" ;;
    *)
      note_fail "container image" "could not check '${IMAGE}' — ${PROBE_SAID:-no answer}" ;;
  esac
fi

# ── 5: NVD API key for the application repository ─────────────────────────────
if [[ -n "${APP_TEMPLATE_REPO:-}" ]]; then
  if [[ "${NVD_API_KEY_SET:-}" == "true" ]]; then
    note_ok "NVD API key" "platform secret NVD_API_KEY is set — it will be copied to the application repository"
  else
    note_fail "NVD API key" "platform secret NVD_API_KEY is not set — the application's CI needs it to download the vulnerability data. Request a key at https://nvd.nist.gov/developers/request-an-api-key and store it with: gh secret set NVD_API_KEY"
  fi
else
  note_ok "NVD API key" "not needed — infra-only run, check skipped"
fi

# ── Report ───────────────────────────────────────────────────────────────────
{
  echo "## Preflight checks"
  echo ""
  echo "| Result | Check | Detail |"
  echo "|--------|-------|--------|"
  for row in "${RESULTS[@]}"; do
    IFS=$'\t' read -r s c d <<<"${row}"
    echo "| ${s} | ${c} | ${d} |"
  done
  echo ""
  if [[ "${FAILED}" -eq 1 ]]; then
    echo "> One or more inputs failed verification. Nothing was created — fix the values above and re-run."
  fi
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

exit "${FAILED}"
