#!/usr/bin/env bash
# watch-run.sh
# Wait for a workflow run on a remote repo to finish and report its
# conclusion. The run is given by id, or discovered by filename or
# display-name match among the runs created since a timestamp. Used by the
# provisioning workflows to observe the first CI run they dispatch in a new
# application repo; the dev deploy runs inside that CI run.
#
# Usage:
#   scripts/watch-run.sh \
#     --repo owner/name \
#     --output-key ci \
#     [--run-id 123456789]               # watch this run, no discovery
#     [--since 2026-04-28T10:00:00Z]     # required without --run-id
#     [--workflow ci.yml]                # match by workflow file
#     [--name-pattern '^Deploy$']        # match by run/workflow display-name
#     [--timeout-min 40]                 # deadline for finding and watching
#
# The default deadline covers build, push and dev deploy on the slowest
# supported cloud (a blue/green deploy alone takes about 20 minutes). Callers
# that bound the job with `timeout-minutes` set it a few minutes above it.
# WATCH_RUN_POLL_SEC sets the polling interval (default 15).
#
# Outputs (appended to $GITHUB_OUTPUT when set):
#   <output-key>_run_id=<id>     (empty if no run was found)
#   <output-key>_run_url=<url>
#   <output-key>_conclusion=<conclusion>
#
# Conclusions emitted:
#   the run's own conclusion when it completes before the deadline
#     (success, failure, cancelled, timed_out, skipped, …; unknown if empty)
#   timed_out  the run was found but had not completed at the deadline; it may
#              still complete (GitHub also uses timed_out for a run that hit
#              its own job timeout)
#   not_found  no matching run appeared before the deadline
#   error      a GitHub API call failed (token, rate limit, network); the
#              ::error:: annotation carries the message
#
# Exit code: always 0 — the conclusion field signals what happened. Callers
# decide whether to fail based on that.

set -uo pipefail

REPO=""; SINCE=""; OUT_KEY=""; RUN_ID=""
WORKFLOW=""; NAME_PATTERN=""; TIMEOUT_MIN=40
POLL_SEC="${WATCH_RUN_POLL_SEC:-15}"
MAX_VIEW_ERRORS=3

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)         REPO="$2";          shift 2 ;;
    --since)        SINCE="$2";         shift 2 ;;
    --run-id)       RUN_ID="$2";        shift 2 ;;
    --output-key)   OUT_KEY="$2";       shift 2 ;;
    --workflow)     WORKFLOW="$2";      shift 2 ;;
    --name-pattern) NAME_PATTERN="$2";  shift 2 ;;
    --timeout-min)  TIMEOUT_MIN="$2";   shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ -z "$REPO"    ]] && { echo "--repo is required"        >&2; exit 2; }
[[ -z "$OUT_KEY" ]] && { echo "--output-key is required"  >&2; exit 2; }
if [[ -z "$RUN_ID" ]]; then
  [[ -z "$SINCE" ]] && { echo "--since is required without --run-id" >&2; exit 2; }
  [[ -z "$WORKFLOW" && -z "$NAME_PATTERN" ]] && { echo "--workflow or --name-pattern required without --run-id" >&2; exit 2; }
fi

emit() {
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "${OUT_KEY}_$1=$2" >> "$GITHUB_OUTPUT"
  fi
  echo "  ${OUT_KEY}_$1=$2"
}

# fail_with <message> — report an API/watch failure and stop.
fail_with() {
  echo "::error::$(tr '\n' ' ' <<<"$1")"
  if [[ -z "${URL:-}" ]]; then
    emit run_id  ""
    emit run_url ""
  fi
  emit conclusion "error"
  exit 0
}

# pause — sleep one polling interval, never past the deadline.
pause() {
  local left=$(( DEADLINE - $(date +%s) ))
  (( left > POLL_SEC )) && left=$POLL_SEC
  (( left > 0 )) && sleep "$left"
  return 0
}

# ── Find the run ──────────────────────────────────────────────────────────────
ERR_FILE=$(mktemp)
trap 'rm -f "$ERR_FILE"' EXIT
DEADLINE=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
[[ -z "$RUN_ID" ]] && echo "Looking for run in ${REPO} created since ${SINCE}…"

while [[ -z "$RUN_ID" && $(date +%s) -lt $DEADLINE ]]; do
  if [[ -n "$WORKFLOW" ]]; then
    RUN_ID=$(gh run list -R "$REPO" --workflow "$WORKFLOW" --created ">${SINCE}" \
              --limit 1 --json databaseId --jq '.[0].databaseId // empty' 2>"$ERR_FILE") \
      || fail_with "Could not list runs in ${REPO}: $(cat "$ERR_FILE")"
  else
    RUN_ID=$(gh run list -R "$REPO" --created ">${SINCE}" --limit 20 \
              --json databaseId,name,workflowName \
              --jq "map(select((.name // .workflowName) | test(\"${NAME_PATTERN}\"; \"i\"))) | .[0].databaseId // empty" 2>"$ERR_FILE") \
      || fail_with "Could not list runs in ${REPO}: $(cat "$ERR_FILE")"
  fi
  [[ -n "$RUN_ID" ]] && break
  pause
done

if [[ -z "$RUN_ID" ]]; then
  echo "::warning::No matching run found within ${TIMEOUT_MIN}m"
  emit run_id      ""
  emit run_url     ""
  emit conclusion  "not_found"
  exit 0
fi

URL="https://github.com/${REPO}/actions/runs/${RUN_ID}"
echo "Found run #${RUN_ID} → ${URL}"
emit run_id  "$RUN_ID"
emit run_url "$URL"

# ── Wait for completion ───────────────────────────────────────────────────────
# Transient API errors are retried; only MAX_VIEW_ERRORS in a row are fatal.
VIEW_ERRORS=0
while :; do
  if STATE=$(gh run view "$RUN_ID" -R "$REPO" --json status,conclusion \
               --jq '"\(.status) \(.conclusion // "")"' 2>"$ERR_FILE"); then
    VIEW_ERRORS=0
    read -r STATUS CONCLUSION <<<"$STATE"
    if [[ "$STATUS" == "completed" ]]; then
      CONCLUSION="${CONCLUSION:-unknown}"
      echo "Conclusion: ${CONCLUSION}"
      emit conclusion "$CONCLUSION"
      exit 0
    fi
  else
    VIEW_ERRORS=$(( VIEW_ERRORS + 1 ))
    if (( VIEW_ERRORS >= MAX_VIEW_ERRORS )); then
      fail_with "Could not read run #${RUN_ID} in ${REPO}: $(cat "$ERR_FILE")"
    fi
    echo "::warning::Could not read run #${RUN_ID} (attempt ${VIEW_ERRORS}/${MAX_VIEW_ERRORS}): $(tr '\n' ' ' <"$ERR_FILE")"
  fi
  (( $(date +%s) >= DEADLINE )) && break
  pause
done

echo "::warning::Run #${RUN_ID} was still '${STATUS:-unknown}' after ${TIMEOUT_MIN}m: ${URL}"
emit conclusion "timed_out"
