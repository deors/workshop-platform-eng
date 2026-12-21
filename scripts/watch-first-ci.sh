#!/usr/bin/env bash
# watch-first-ci.sh — watch the first CI run of a new application repository
# with watch-run.sh, and rerun it once when GitHub rejected it at "Set up job"
# because the allowed-actions policy had not yet applied to the repository
# after start-first-ci.sh enabled Actions. Every other result is reported as is.
#
# Inputs via environment:
#   REPO_FULL       owner/name of the application repository        (required)
#   WORKFLOW_FILE   CI workflow file name, e.g. ci.yml               (required)
#   GH_TOKEN        token able to read and rerun the repo's runs    (required)
#   RUN_ID          run to watch; empty finds it by WORKFLOW_FILE created since SINCE
#   SINCE           UTC timestamp taken before the dispatch         (required without RUN_ID)
#   WATCH_TIMEOUT_MIN     deadline for the first watch and the rerun together (default 40)
#   RERUN_DELAY           seconds to wait before rerunning            (default 20)
#   RERUN_START_ATTEMPTS, RERUN_START_INTERVAL
#                         polls for the rerun to register             (default 12 × 5s)
#
# Outputs (appended to $GITHUB_OUTPUT), as watch-run.sh with output key "ci":
#   ci_run_id, ci_run_url, ci_conclusion
#   ci_retried      true when the run was rerun after the policy rejection
#
# Exit code: always 0 — ci_conclusion signals what happened.
#
# Requires: gh, jq.

set -uo pipefail

: "${REPO_FULL:?}" "${WORKFLOW_FILE:?}" "${GH_TOKEN:?}"
OUTPUT="${GITHUB_OUTPUT:-/dev/null}"
TIMEOUT_MIN="${WATCH_TIMEOUT_MIN:-40}"
RERUN_DELAY="${RERUN_DELAY:-20}"
RERUN_START_ATTEMPTS="${RERUN_START_ATTEMPTS:-12}"
RERUN_START_INTERVAL="${RERUN_START_INTERVAL:-5}"

HERE=$(cd "$(dirname "$0")" && pwd)
WATCH_OUT=$(mktemp)
ERR_FILE=$(mktemp)
trap 'rm -f "$WATCH_OUT" "$ERR_FILE"' EXIT
STARTED=$(date +%s)

# watch <timeout-min> — run watch-run.sh, keeping its outputs in WATCH_OUT.
watch() {
  : > "$WATCH_OUT"
  GITHUB_OUTPUT="$WATCH_OUT" bash "${HERE}/watch-run.sh" \
    --repo        "$REPO_FULL" \
    --workflow    "$WORKFLOW_FILE" \
    --run-id      "${RUN_ID:-}" \
    --since       "${SINCE:-}" \
    --timeout-min "$1" \
    --output-key  ci
}

value() { sed -n "s/^ci_$1=//p" "$WATCH_OUT" | tail -1; }

# policy_rejected — true when every failed job of the run's latest attempt
# failed at "Set up job" and one carries GitHub's allowed-actions rejection.
policy_rejected() {
  local failed id messages
  failed=$(gh api "repos/${REPO_FULL}/actions/runs/${RUN_ID}/jobs?filter=latest&per_page=100" \
             --jq '[.jobs[] | select(.conclusion == "failure")
                    | {id, setup_only: ([.steps[]? | select(.conclusion == "failure") | .name]
                                        | . == [] or . == ["Set up job"])}]' 2>"$ERR_FILE") \
    || { echo "::warning::Could not read the jobs of CI run #${RUN_ID}: $(tr '\n' ' ' <"$ERR_FILE")"; return 1; }
  [[ "$(jq 'length > 0 and all(.[]; .setup_only)' <<<"$failed")" == "true" ]] || return 1
  for id in $(jq -r '.[].id' <<<"$failed"); do
    messages=$(gh api "repos/${REPO_FULL}/check-runs/${id}/annotations" \
                 --jq '.[] | select(.annotation_level == "failure") | .message' 2>/dev/null) || continue
    grep -qE 'are not allowed in [^ ]+ because' <<<"$messages" && return 0
  done
  return 1
}

run_attempt() { gh api "repos/${REPO_FULL}/actions/runs/${RUN_ID}" --jq '.run_attempt' 2>/dev/null || true; }

watch "$TIMEOUT_MIN"
RUN_ID=$(value run_id)
RUN_URL=$(value run_url)
CONCLUSION=$(value conclusion)
RETRIED=false

if [[ "$CONCLUSION" == "failure" && -n "$RUN_ID" ]] && policy_rejected; then
  echo "::warning::CI run #${RUN_ID} was rejected at set-up: the allowed-actions policy had not yet applied after Actions was enabled. Rerunning it once in ${RERUN_DELAY}s."
  sleep "$RERUN_DELAY"
  BEFORE=$(run_attempt)
  if gh run rerun "$RUN_ID" -R "$REPO_FULL" 2>"$ERR_FILE"; then
    RETRIED=true
    for _ in $(seq 1 "$RERUN_START_ATTEMPTS"); do
      NOW=$(run_attempt)
      [[ -n "$NOW" && "$NOW" != "$BEFORE" ]] && break
      sleep "$RERUN_START_INTERVAL"
    done
    [[ -n "${NOW:-}" && "$NOW" != "$BEFORE" ]] \
      || echo "::warning::The rerun of CI run #${RUN_ID} did not show up as a new attempt; reporting the run's current state"
    LEFT=$(( TIMEOUT_MIN - ( $(date +%s) - STARTED ) / 60 ))
    (( LEFT < 1 )) && LEFT=1
    watch "$LEFT"
    CONCLUSION=$(value conclusion)
  else
    echo "::warning::Could not rerun CI run #${RUN_ID}: $(tr '\n' ' ' <"$ERR_FILE")"
  fi
fi

{
  echo "ci_run_id=${RUN_ID}"
  echo "ci_run_url=${RUN_URL}"
  echo "ci_conclusion=${CONCLUSION}"
  echo "ci_retried=${RETRIED}"
} >> "$OUTPUT"
echo "  ci_retried=${RETRIED}"
exit 0
