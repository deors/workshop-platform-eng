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
#     [--timeout-min 20]
#
# Outputs (appended to $GITHUB_OUTPUT when set):
#   <output-key>_run_id=<id>     (empty if no run was found)
#   <output-key>_run_url=<url>
#   <output-key>_conclusion=<success|failure|cancelled|timed_out|skipped|unknown|not_found|error>
#
# `not_found` means no matching run appeared before the timeout; `error` means
# a GitHub API call failed (token, rate limit, network) or the watch ended
# without the run completing — the ::error:: annotation carries the message.
#
# Exit code: always 0 — the conclusion field signals what happened. Callers
# decide whether to fail based on that.

set -uo pipefail

REPO=""; SINCE=""; OUT_KEY=""; RUN_ID=""
WORKFLOW=""; NAME_PATTERN=""; TIMEOUT_MIN=20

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
  sleep 5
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
# `--exit-status` makes a failed run exit non-zero too, so the watch's own exit
# code says nothing; the run's status afterwards decides.
WATCH_ERR=$(gh run watch "$RUN_ID" -R "$REPO" --exit-status 2>&1 >/dev/null) || true

STATE=$(gh run view "$RUN_ID" -R "$REPO" --json status,conclusion \
          --jq '"\(.status) \(.conclusion // "unknown")"' 2>"$ERR_FILE") \
  || fail_with "Could not read run #${RUN_ID} in ${REPO}: $(cat "$ERR_FILE")"
read -r STATUS CONCLUSION <<<"$STATE"

if [[ "$STATUS" != "completed" ]]; then
  fail_with "Watching run #${RUN_ID} ended while it was still '${STATUS}': ${WATCH_ERR:-no error output}"
fi
CONCLUSION="${CONCLUSION:-unknown}"
echo "Conclusion: ${CONCLUSION}"
emit conclusion "$CONCLUSION"
