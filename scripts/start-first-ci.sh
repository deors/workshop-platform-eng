#!/usr/bin/env bash
# start-first-ci.sh — start the first CI run of an application repository that
# create-repo-from-template.sh left with Actions disabled: enable Actions, then
# dispatch the CI workflow on the default branch.
#
# Inputs via environment:
#   REPO_FULL      owner/name of the application repository         (required)
#   WORKFLOW_FILE  CI workflow file name, e.g. ci.yml                (required)
#   GH_TOKEN       token able to administer the repository           (required)
#
# Outputs (appended to $GITHUB_OUTPUT):
#   run_id         id of the dispatched run; empty if the API did not return it
#   dispatched_at  UTC timestamp taken just before the dispatch, to find the
#                  run when run_id is empty
#
# A run dispatched right after Actions is enabled can still be checked against
# a stricter allowed-actions policy and fail at "Set up job";
# watch-first-ci.sh reruns it once when that happens.
#
# Requires: gh.

set -euo pipefail

: "${REPO_FULL:?}" "${WORKFLOW_FILE:?}" "${GH_TOKEN:?}"
OUTPUT="${GITHUB_OUTPUT:-/dev/null}"
DISPATCH_ATTEMPTS="${DISPATCH_ATTEMPTS:-6}"
DISPATCH_INTERVAL="${DISPATCH_INTERVAL:-5}"
POLICY_ATTEMPTS="${POLICY_ATTEMPTS:-10}"
POLICY_INTERVAL="${POLICY_INTERVAL:-3}"
POLICY_SETTLE_SECONDS="${POLICY_SETTLE_SECONDS:-10}"

gh api -X PUT "repos/${REPO_FULL}/actions/permissions" -F enabled=true --silent
echo "Enabled Actions on ${REPO_FULL}"

POLICY=""
for attempt in $(seq 1 "${POLICY_ATTEMPTS}"); do
  POLICY=$(gh api "repos/${REPO_FULL}/actions/permissions" \
             --jq '"\(.enabled) \(.allowed_actions // "")"' 2>/dev/null || true)
  [[ "${POLICY%% *}" == "true" ]] && break
  if [[ "${attempt}" == "${POLICY_ATTEMPTS}" ]]; then
    echo "::error::Actions on ${REPO_FULL} still reads as disabled after enabling it (last read: '${POLICY:-no answer}')"
    exit 1
  fi
  sleep "${POLICY_INTERVAL}"
done
echo "Actions policy on ${REPO_FULL}: enabled, allowed actions '${POLICY#* }'; waiting ${POLICY_SETTLE_SECONDS}s for it to apply to new runs"
sleep "${POLICY_SETTLE_SECONDS}"

BRANCH=$(gh api "repos/${REPO_FULL}" --jq '.default_branch')
DISPATCHED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# The workflow can take a few seconds to become dispatchable after Actions is
# enabled.
RESPONSE=""
for attempt in $(seq 1 "${DISPATCH_ATTEMPTS}"); do
  if RESPONSE=$(gh api -X POST "repos/${REPO_FULL}/actions/workflows/${WORKFLOW_FILE}/dispatches" \
                  -f "ref=${BRANCH}" -F return_run_details=true 2>&1); then
    break
  fi
  if [[ "${attempt}" == "${DISPATCH_ATTEMPTS}" ]]; then
    echo "::error::Could not dispatch ${WORKFLOW_FILE} on ${REPO_FULL}@${BRANCH}: $(tr '\n' ' ' <<<"${RESPONSE}")"
    exit 1
  fi
  sleep "${DISPATCH_INTERVAL}"
done

RUN_ID=$(jq -r '.workflow_run_id // empty' <<<"${RESPONSE}" 2>/dev/null || true)
echo "Dispatched ${WORKFLOW_FILE} on ${REPO_FULL}@${BRANCH}${RUN_ID:+ as run ${RUN_ID}}"

{
  echo "run_id=${RUN_ID}"
  echo "dispatched_at=${DISPATCHED_AT}"
} >> "${OUTPUT}"
