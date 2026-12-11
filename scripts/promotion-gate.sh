#!/usr/bin/env bash
# promotion-gate.sh — environment promotion gate for the provisioning
# workflows (P16).
#
# Promotion order is dev → staging → prod: staging cannot be first-provisioned
# before dev, nor prod before dev + staging. A prerequisite counts as satisfied
# when it is part of this same request (so 'all' always passes, with no
# lookups) or already provisioned. Reconciling an environment that already
# exists is always allowed, even if a prerequisite has since been deleted —
# the gate orders FIRST provisioning, it does not police steady state.
#
# "Already provisioned" is judged from the tfstate backend, the only signal
# that also works for infra-only runs: the environment's state object exists
# AND tracks at least one resource (a torn-down environment can leave an
# accurate empty state behind). Only the backend's specific not-found signal
# means "not provisioned"; any other failure — authentication, transport, a
# failed or unparseable state read — fails the gate with the CLI's message.
# Only the resource count is read; state contents are never printed.
#
# Every verdict lands in the job summary, pass or fail.
#
# Usage: promotion-gate.sh <azure|aws|gcp>
#
# Inputs via environment:
#   ENVS_JSON                JSON array of the requested environments (required)
#   TFSTATE_STORAGE_ACCOUNT  state storage account                  (azure)
#   TFSTATE_RESOURCE_GROUP   resource group of that account         (azure)
#   TFSTATE_BUCKET           state bucket                           (aws, gcp)
#
# Requires: jq and the cloud's CLI, logged in.

set -euo pipefail

CLOUD="${1:-}"
case "$CLOUD" in
  azure) : "${TFSTATE_STORAGE_ACCOUNT:?}" "${TFSTATE_RESOURCE_GROUP:?}" ;;
  aws|gcp) : "${TFSTATE_BUCKET:?}" ;;
  *) echo "::error::Usage: promotion-gate.sh <azure|aws|gcp>" >&2; exit 2 ;;
esac

ENVS=$(jq -r '.[]' <<<"${ENVS_JSON:?}")
in_set() { grep -qx "$1" <<<"$ENVS"; }

STATE_FILE=$(mktemp)
trap 'rm -f "$STATE_FILE"' EXIT

ROWS=()   # "status<TAB>environment<TAB>detail" rows for the summary table
GATE_RC=0
note() { ROWS+=("$1	$2	$3"); }
summary() {
  {
    echo "## Environment promotion gate"
    echo ""
    echo "| Result | Environment | Detail |"
    echo "|--------|-------------|--------|"
    local ROW S E D
    for ROW in "${ROWS[@]}"; do
      IFS=$'\t' read -r S E D <<<"$ROW"
      echo "| $S | $E | $D |"
    done
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

query_failed() {
  local OUT
  OUT=$(tr '\n' ' ' <<<"$2" | tr '|' '/')
  note "❌" "$1" "state backend query failed: ${OUT}"
  summary
  echo "::error::Environment promotion gate could not check '$1' (state backend query failed): ${OUT}"
  exit 1
}

# ── Per-cloud state backend access ───────────────────────────────────────────
# state_present ENV: 0 = state object exists, 1 = backend reports it missing;
#   any other failure exits through query_failed.
# state_read ENV: copies the state object into $STATE_FILE; CLI errors go to
#   stderr and the exit status is non-zero.

azure_state_present() {
  local OUT
  # A missing account is not reachable through the data plane (its hostname
  # does not resolve), so its absence is read from Resource Manager.
  if ! OUT=$(az storage account show \
               --resource-group "$TFSTATE_RESOURCE_GROUP" \
               --name           "$TFSTATE_STORAGE_ACCOUNT" \
               --query id --output tsv 2>&1 >/dev/null); then
    grep -qE '\b(ResourceGroupNotFound|ResourceNotFound)\b' <<<"$OUT" && return 1
    query_failed "$1" "$OUT"
  fi
  # 'exists' already answers false for a missing container or blob.
  if ! OUT=$(az storage blob exists \
               --account-name   "$TFSTATE_STORAGE_ACCOUNT" \
               --container-name tfstate \
               --name           "$1/terraform.tfstate" \
               --auth-mode      login \
               --query exists --output tsv 2>&1); then
    query_failed "$1" "$OUT"
  fi
  [[ "$OUT" == "true" ]]
}
azure_state_read() {
  az storage blob download \
    --account-name   "$TFSTATE_STORAGE_ACCOUNT" \
    --container-name tfstate \
    --name           "$1/terraform.tfstate" \
    --auth-mode      login \
    --file           "$STATE_FILE" \
    --no-progress --output none
}

aws_state_present() {
  local OUT
  if ! OUT=$(aws s3api head-object --bucket "$TFSTATE_BUCKET" --key "$1/terraform.tfstate" 2>&1 >/dev/null); then
    grep -qE 'An error occurred \((404|NoSuchBucket|NoSuchKey)\)' <<<"$OUT" && return 1
    query_failed "$1" "$OUT"
  fi
}
aws_state_read() {
  aws s3 cp "s3://${TFSTATE_BUCKET}/$1/terraform.tfstate" "$STATE_FILE" --only-show-errors
}

gcp_state_present() {
  local OUT
  if ! OUT=$(gcloud storage objects describe "gs://${TFSTATE_BUCKET}/$1/default.tfstate" --format='value(name)' 2>&1 >/dev/null); then
    grep -qE '404|NotFoundError' <<<"$OUT" && return 1
    query_failed "$1" "$OUT"
  fi
}
gcp_state_read() {
  gcloud storage cat "gs://${TFSTATE_BUCKET}/$1/default.tfstate" > "$STATE_FILE"
}

provisioned() {
  local OUT N
  "${CLOUD}_state_present" "$1" || return 1
  OUT=$("${CLOUD}_state_read" "$1" 2>&1) || query_failed "$1" "$OUT"
  N=$(jq '.resources | length' "$STATE_FILE" 2>&1) || query_failed "$1" "state is not readable as JSON: $N"
  [[ "$N" -gt 0 ]]
}

# ── Promotion order ──────────────────────────────────────────────────────────
require() {
  local TARGET="$1"; shift
  in_set "$TARGET" || return 0
  local DETAIL=() MISSING=() P
  for P in "$@"; do
    if in_set "$P"; then
      DETAIL+=("'$P' provisioned in this same run")
    elif provisioned "$P"; then
      DETAIL+=("'$P' already provisioned")
    else
      MISSING+=("$P")
    fi
  done
  if [[ ${#MISSING[@]} -eq 0 ]]; then
    local JOINED; JOINED=$(printf '%s; ' "${DETAIL[@]}"); JOINED="${JOINED%; }"
    note "✅" "$TARGET" "$JOINED"
    return 0
  fi
  if provisioned "$TARGET"; then
    note "✅" "$TARGET" "already provisioned — reconcile allowed although prerequisite(s) no longer exist: ${MISSING[*]}"
    echo "'$TARGET' is already provisioned — reconcile allowed although prerequisite(s) no longer exist: ${MISSING[*]}"
    return 0
  fi
  note "❌" "$TARGET" "prerequisite environment(s) not provisioned yet: ${MISSING[*]} — provision ${MISSING[*]} first, or request 'all'"
  echo "::error::Environment promotion gate: '$TARGET' requested, but prerequisite environment(s) not provisioned yet: ${MISSING[*]}. Provision ${MISSING[*]} first, or request 'all'."
  GATE_RC=1
}

if in_set dev; then
  note "✅" "dev" "no prerequisites — promotion order starts here"
fi
require staging dev
require prod dev staging

summary
if [[ "$GATE_RC" -eq 0 ]]; then
  echo "Environment promotion gate passed."
fi
exit "$GATE_RC"
