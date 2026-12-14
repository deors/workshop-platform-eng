#!/usr/bin/env bash
# create-repo-from-template.sh — idempotent "create a repository from a
# template" for the provisioning workflows:
#
#   1. if the repository already exists, report it and stop; a lookup that
#      fails other than with HTTP 404 fails the script with the API's message
#   2. otherwise create it with the template's `generate` endpoint
#   3. wait until its default branch is queryable (`generate` is async)
#   4. when a template ref is given, replace the default branch with the
#      template's content at that ref, as a single parentless commit whose
#      message records the resolved template SHA
#
# Inputs via environment:
#   REPO_FULL     owner/name of the repository to create            (required)
#   TEMPLATE      owner/name of the template repository             (required)
#   TEMPLATE_REF  tag, branch or SHA to pin the content to, or empty
#   DESCRIPTION   repository description                            (required)
#   PRIVATE       true | false — visibility of a created repository (required)
#   GH_TOKEN      token able to create repositories under the owner and push
#
# Outputs (appended to $GITHUB_OUTPUT):
#   repo_existed  true | false
#   created_at    UTC timestamp taken just before `generate`; only when created
#
# Requires: gh, git.

set -euo pipefail

: "${REPO_FULL:?}" "${TEMPLATE:?}" "${DESCRIPTION:?}" "${PRIVATE:?}" "${GH_TOKEN:?}"
TEMPLATE_REF="${TEMPLATE_REF:-}"
OUTPUT="${GITHUB_OUTPUT:-/dev/null}"
READY_ATTEMPTS="${READY_ATTEMPTS:-30}"
READY_INTERVAL="${READY_INTERVAL:-2}"

if LOOKUP_ERR=$(gh api "repos/${REPO_FULL}" --silent 2>&1); then
  echo "Repository ${REPO_FULL} already exists — skipping creation"
  echo "repo_existed=true" >> "${OUTPUT}"
  exit 0
elif ! grep -q "HTTP 404" <<<"${LOOKUP_ERR}"; then
  echo "::error::Could not check whether ${REPO_FULL} exists: $(tr '\n' ' ' <<<"${LOOKUP_ERR}")"
  exit 1
fi

# Lets callers find the CI run that the first pushed commit triggers.
echo "created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "${OUTPUT}"

echo "Creating ${REPO_FULL} from template ${TEMPLATE}…"
gh api -X POST "repos/${TEMPLATE}/generate" \
  -f "owner=${REPO_FULL%%/*}" \
  -f "name=${REPO_FULL#*/}" \
  -f "description=${DESCRIPTION}" \
  -F "private=${PRIVATE}" \
  -F "include_all_branches=false"

READY=false
DEFAULT_BRANCH=""
for _ in $(seq 1 "${READY_ATTEMPTS}"); do
  DEFAULT_BRANCH=$(gh api "repos/${REPO_FULL}" --jq '.default_branch // ""' 2>/dev/null || true)
  if [[ -n "${DEFAULT_BRANCH}" ]] && gh api "repos/${REPO_FULL}/branches/${DEFAULT_BRANCH}" --silent 2>/dev/null; then
    READY=true
    break
  fi
  sleep "${READY_INTERVAL}"
done

if [[ "${READY}" != "true" ]]; then
  echo "::error::Repository ${REPO_FULL} was created but its default branch did not become ready in time"
  exit 1
fi

# `generate` always seeds from the template's default branch, with one commit.
if [[ -n "${TEMPLATE_REF}" ]]; then
  echo "Pinning ${REPO_FULL} to template ref ${TEMPLATE_REF}…"
  PIN_DIR=$(mktemp -d)
  trap 'rm -rf "${PIN_DIR}"' EXIT
  git clone "https://x-access-token:${GH_TOKEN}@github.com/${TEMPLATE}.git" "${PIN_DIR}"
  git -C "${PIN_DIR}" checkout "${TEMPLATE_REF}"
  git -C "${PIN_DIR}" remote add target \
    "https://x-access-token:${GH_TOKEN}@github.com/${REPO_FULL}.git"
  git -C "${PIN_DIR}" config user.name  "github-actions[bot]"
  git -C "${PIN_DIR}" config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  PIN_SHA=$(git -C "${PIN_DIR}" rev-parse HEAD)
  PIN_COMMIT=$(git -C "${PIN_DIR}" commit-tree "HEAD^{tree}" \
    -m "Initial commit from ${TEMPLATE}@${PIN_SHA} (requested ref: ${TEMPLATE_REF})")
  git -C "${PIN_DIR}" push --force target "${PIN_COMMIT}:refs/heads/${DEFAULT_BRANCH}"
  echo "Pinned ${REPO_FULL} default branch to template commit ${PIN_SHA}, squashed to a single commit"
fi

echo "repo_existed=false" >> "${OUTPUT}"
