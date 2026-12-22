#!/usr/bin/env bash
# create-repo-from-template.sh — idempotent "create a repository from a
# template" for the provisioning workflows:
#
#   1. if the repository already exists, report it and stop; a lookup that
#      fails other than with HTTP 404 fails the script with the API's message
#   2. otherwise create it with the template's `generate` endpoint
#   3. with GATE_ACTIONS, disable Actions on it at once, so the pushes that
#      seed it start no workflow run
#   4. wait until its default branch is queryable (`generate` is async)
#   5. when a template ref is given, replace the default branch with the
#      template's content at that ref, as a single parentless commit whose
#      message records the resolved template SHA
#   6. with GATE_ACTIONS, delete any run that started before Actions was
#      disabled; the caller enables Actions and starts the first run itself
#
# Inputs via environment:
#   REPO_FULL     owner/name of the repository to create            (required)
#   TEMPLATE      owner/name of the template repository             (required)
#   TEMPLATE_REF  tag, branch or SHA to pin the content to, or empty
#   DESCRIPTION   repository description                            (required)
#   PRIVATE       true | false — visibility of a created repository (required)
#   GATE_ACTIONS  true to leave a created repository with Actions disabled
#   GH_TOKEN      token able to create repositories under the owner and push
#
# Outputs (appended to $GITHUB_OUTPUT):
#   repo_existed      true | false
#   first_ci_pending  true when GATE_ACTIONS is set and the repository was
#                     created now, or exists with Actions disabled and no
#                     workflow run yet (an earlier attempt stopped before the
#                     first CI run); false otherwise
#   head_sha          commit at the head of the default branch once the script
#                     is done; the caller pins every later checkout to it
#   template_sha      template commit the content was pinned to, or empty when
#                     no template ref was applied in this call
#
# Requires: gh, git.

set -euo pipefail

: "${REPO_FULL:?}" "${TEMPLATE:?}" "${DESCRIPTION:?}" "${PRIVATE:?}" "${GH_TOKEN:?}"
TEMPLATE_REF="${TEMPLATE_REF:-}"
GATE_ACTIONS="${GATE_ACTIONS:-false}"
OUTPUT="${GITHUB_OUTPUT:-/dev/null}"
READY_ATTEMPTS="${READY_ATTEMPTS:-30}"
READY_INTERVAL="${READY_INTERVAL:-2}"
# A disabled repository can take more than a minute to end a queued run.
SEED_RUN_TIMEOUT="${SEED_RUN_TIMEOUT:-300}"
SEED_RUN_INTERVAL="${SEED_RUN_INTERVAL:-2}"
# GitHub creates the run for a push several seconds after the push; a run that
# raced the disable shows up within this window.
SETTLE_SECONDS="${SETTLE_SECONDS:-15}"

default_branch_head() {
  local branch sha
  branch=$(gh api "repos/${REPO_FULL}" --jq '.default_branch') \
    && sha=$(gh api "repos/${REPO_FULL}/branches/${branch}" --jq '.commit.sha') \
    && [[ "${sha}" =~ ^[0-9a-f]{40}$ ]] \
    || { echo "::error::Could not resolve the default-branch head of ${REPO_FULL}" >&2; return 1; }
  echo "${sha}"
}

if LOOKUP_ERR=$(gh api "repos/${REPO_FULL}" --silent 2>&1); then
  echo "Repository ${REPO_FULL} already exists — skipping creation"
  echo "repo_existed=true" >> "${OUTPUT}"
  PENDING=false
  if [[ "${GATE_ACTIONS}" == "true" ]]; then
    STATE=$(gh api "repos/${REPO_FULL}/actions/permissions" --jq '.enabled') \
      || { echo "::error::Could not read the Actions settings of ${REPO_FULL}"; exit 1; }
    if [[ "${STATE}" == "false" ]]; then
      RUNS=$(gh api "repos/${REPO_FULL}/actions/runs?per_page=1" --jq '.total_count') \
        || { echo "::error::Could not list the workflow runs of ${REPO_FULL}"; exit 1; }
      [[ "${RUNS}" == "0" ]] && PENDING=true
    fi
  fi
  [[ "${PENDING}" == "true" ]] && echo "Actions is still disabled and no run exists — the first CI run is still pending"
  echo "first_ci_pending=${PENDING}" >> "${OUTPUT}"
  HEAD_SHA=$(default_branch_head)
  echo "Default branch head: ${HEAD_SHA}"
  {
    echo "head_sha=${HEAD_SHA}"
    echo "template_sha="
  } >> "${OUTPUT}"
  exit 0
elif ! grep -q "HTTP 404" <<<"${LOOKUP_ERR}"; then
  echo "::error::Could not check whether ${REPO_FULL} exists: $(tr '\n' ' ' <<<"${LOOKUP_ERR}")"
  exit 1
fi

echo "Creating ${REPO_FULL} from template ${TEMPLATE}…"
gh api -X POST "repos/${TEMPLATE}/generate" \
  -f "owner=${REPO_FULL%%/*}" \
  -f "name=${REPO_FULL#*/}" \
  -f "description=${DESCRIPTION}" \
  -F "private=${PRIVATE}" \
  -F "include_all_branches=false"
GENERATED_AT=$(date +%s)

if [[ "${GATE_ACTIONS}" == "true" ]]; then
  gh api -X PUT "repos/${REPO_FULL}/actions/permissions" -F enabled=false --silent
  echo "Disabled Actions on ${REPO_FULL} until the platform has configured it"
fi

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
PIN_SHA=""
PIN_COMMIT=""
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

if [[ "${GATE_ACTIONS}" == "true" ]]; then
  WAIT=$(( GENERATED_AT + SETTLE_SECONDS - $(date +%s) ))
  (( WAIT > 0 )) && sleep "${WAIT}"
  # A run can only be deleted once completed. The run list keeps showing a
  # deleted run for a while, so each run is deleted once and then left out.
  DEADLINE=$(( $(date +%s) + SEED_RUN_TIMEOUT ))
  DELETED=" "
  while :; do
    RUNS=$(gh api "repos/${REPO_FULL}/actions/runs" \
             --jq '.workflow_runs[] | "\(.id) \(.status)"') \
      || { echo "::error::Could not list the workflow runs of ${REPO_FULL}"; exit 1; }
    REMAINING=""
    DELETED_NOW=false
    while read -r RUN_ID RUN_STATUS; do
      [[ -z "${RUN_ID}" || "${DELETED}" == *" ${RUN_ID} "* ]] && continue
      if [[ "${RUN_STATUS}" == "completed" ]]; then
        gh api -X DELETE "repos/${REPO_FULL}/actions/runs/${RUN_ID}" --silent
        DELETED+="${RUN_ID} "
        DELETED_NOW=true
        echo "Deleted seed run ${RUN_ID}, started before Actions was disabled"
      else
        REMAINING+="${RUN_ID} ${RUN_STATUS}, "
      fi
    done <<<"${RUNS}"
    # Clean once a listing shows nothing new: no run left to delete or to wait for.
    [[ -z "${REMAINING}" && "${DELETED_NOW}" == "false" ]] && break
    # At the deadline, a pass that only deleted runs still leaves a clean repository.
    if (( $(date +%s) >= DEADLINE )); then
      [[ -z "${REMAINING}" ]] && break
      echo "::error::Runs started before Actions was disabled on ${REPO_FULL} did not complete within ${SEED_RUN_TIMEOUT}s: ${REMAINING%, }"
      exit 1
    fi
    sleep "${SEED_RUN_INTERVAL}"
  done
fi

# The pushed commit is known exactly; the branches API may still lag behind it.
HEAD_SHA="${PIN_COMMIT:-$(default_branch_head)}"
echo "Default branch head: ${HEAD_SHA}"
{
  echo "repo_existed=false"
  echo "first_ci_pending=${GATE_ACTIONS}"
  echo "head_sha=${HEAD_SHA}"
  echo "template_sha=${PIN_SHA}"
} >> "${OUTPUT}"
