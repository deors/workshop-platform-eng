#!/usr/bin/env bash
# teardown-destroy-choice.sh — decides whether a single-environment teardown
# runs `tofu destroy`, from the environment's state and the app's infra repo.
#
#   state                      infra repo   destroy
#   missing                    either       skipped: nothing to destroy
#   no managed resources       either       skipped: nothing to destroy
#   managed resources          present      runs from the infra repo
#   managed resources          gone         skipped, state kept, job fails
#
# The state is read straight from the backend, so no configuration is needed
# to tell an empty environment from a populated one. Without the infra repo
# the configuration is unknown and nothing is guessed: the post-destroy sweep
# reports what remains.
#
# Usage: teardown-destroy-choice.sh <aws|azure>
#
# Inputs via environment:
#   APP_NAME, ENVIRONMENT  application and environment
#   INFRA_REPO_FULL        owner/name of the app's infra repo
#   GH_TOKEN               token allowed to read INFRA_REPO_FULL
#   AWS_REGION             region of the state bucket                 (aws)
#   SUBSCRIPTION_ID        subscription of the state storage account  (azure)
#
# Outputs (GITHUB_OUTPUT):
#   run                 true when destroy must run
#   skipped_with_state  true when the state lists resources and destroy cannot run
#   state_resources     managed resources in the state, empty when there is no state
#   destroy_status      human-readable outcome, when destroy does not run
#   tfstate_bucket      state bucket                                 (aws)
#   storage_account     state storage account                        (azure)
#
# Exit status: 0 when a decision was made, 1 when the state or the repo could
# not be read (never read as "missing"), 2 on bad usage.
#
# Requires: jq, gh, and aws or az.

set -euo pipefail

CLOUD="${1:-}"
case "$CLOUD" in
  aws|azure) ;;
  *) echo "::error::Usage: teardown-destroy-choice.sh <aws|azure>" >&2; exit 2 ;;
esac

: "${APP_NAME:?}" "${ENVIRONMENT:?}" "${INFRA_REPO_FULL:?}" "${GITHUB_OUTPUT:?}"

KEY="${ENVIRONMENT}/terraform.tfstate"
STATE_FILE=$(mktemp)
ERR_FILE=$(mktemp)
trap 'rm -f "$STATE_FILE" "$ERR_FILE"' EXIT

out() { echo "$1" >> "$GITHUB_OUTPUT"; }

# Downloads the state into STATE_FILE. Returns 0 when downloaded, 3 when the
# backend reports the bucket, account or state object missing, 1 on any other
# error. The not-found signals match those of promotion-gate.sh.
fetch_state_aws() {
  : "${AWS_REGION:?}"
  local account
  if ! account=$(aws sts get-caller-identity --query Account --output text 2>"$ERR_FILE"); then
    cat "$ERR_FILE" >&2
    echo "::error::Could not read the AWS account of the current credentials" >&2
    return 1
  fi
  # Must match the formula in scripts/bootstrap-tfstate-aws.sh exactly.
  local app_short acct_short bucket
  app_short=$(echo "$APP_NAME" | tr '[:upper:]' '[:lower:]' | tr -d '_' | cut -c1-20)
  acct_short=$(echo "$account" | cut -c1-8)
  bucket="tf-state-${app_short}-${acct_short}"
  out "tfstate_bucket=${bucket}"
  echo "State: s3://${bucket}/${KEY}"

  if ! aws s3api head-object --bucket "$bucket" --key "$KEY" >/dev/null 2>"$ERR_FILE"; then
    grep -qE 'An error occurred \((404|NoSuchBucket|NoSuchKey)\)' "$ERR_FILE" && return 3
    cat "$ERR_FILE" >&2
    echo "::error::Could not query the state s3://${bucket}/${KEY}" >&2
    return 1
  fi
  if ! aws s3 cp "s3://${bucket}/${KEY}" "$STATE_FILE" --only-show-errors 2>"$ERR_FILE"; then
    cat "$ERR_FILE" >&2
    echo "::error::Could not read the state s3://${bucket}/${KEY}" >&2
    return 1
  fi
}

fetch_state_azure() {
  : "${SUBSCRIPTION_ID:?}"
  # Must match the formula in scripts/bootstrap-tfstate-azure.sh exactly.
  local app_short sub_short account
  app_short=$(echo "$APP_NAME"        | tr -d '-' | tr '[:upper:]' '[:lower:]' | cut -c1-12)
  sub_short=$(echo "$SUBSCRIPTION_ID" | tr -d '-'                              | cut -c1-8)
  account="sttf${app_short}${sub_short}"
  out "storage_account=${account}"
  echo "State: ${account}/tfstate/${KEY}"

  # A missing account is not reachable through the data plane, so its
  # absence is read from Resource Manager.
  if ! az storage account show --name "$account" --resource-group "rg-${APP_NAME}-tfstate" \
         --query id --output none 2>"$ERR_FILE"; then
    grep -qE '\b(ResourceGroupNotFound|ResourceNotFound)\b' "$ERR_FILE" && return 3
    cat "$ERR_FILE" >&2
    echo "::error::Could not query the state backend '${account}'" >&2
    return 1
  fi
  # 'exists' answers false for a missing container or blob.
  local exists
  if ! exists=$(az storage blob exists --account-name "$account" --container-name tfstate --name "$KEY" \
                  --auth-mode login --query exists --output tsv 2>"$ERR_FILE"); then
    cat "$ERR_FILE" >&2
    echo "::error::Could not query the state blob '${account}/tfstate/${KEY}'" >&2
    return 1
  fi
  [[ "$exists" == "true" ]] || return 3
  if ! az storage blob download --account-name "$account" --container-name tfstate --name "$KEY" \
         --file "$STATE_FILE" --auth-mode login --overwrite --no-progress --output none 2>"$ERR_FILE"; then
    cat "$ERR_FILE" >&2
    echo "::error::Could not read the state blob '${account}/tfstate/${KEY}'" >&2
    return 1
  fi
}

RC=0
"fetch_state_${CLOUD}" || RC=$?
case "$RC" in
  0) ;;
  3)
    echo "No state for ${APP_NAME}/${ENVIRONMENT} — nothing to destroy."
    out "run=false"
    out "skipped_with_state=false"
    out "state_resources="
    out "destroy_status=Nothing to destroy (no state)"
    exit 0
    ;;
  *) exit 1 ;;
esac

if ! COUNT=$(jq '[.resources[]? | select(.mode == "managed")] | length' "$STATE_FILE" 2>"$ERR_FILE"); then
  cat "$ERR_FILE" >&2
  echo "::error::The state for ${APP_NAME}/${ENVIRONMENT} is not valid JSON" >&2
  exit 1
fi
out "state_resources=${COUNT}"

if [[ "$COUNT" -eq 0 ]]; then
  echo "The state lists no managed resources — nothing to destroy."
  out "run=false"
  out "skipped_with_state=false"
  out "destroy_status=Nothing to destroy (empty state)"
  exit 0
fi

if OUT=$(gh api "repos/${INFRA_REPO_FULL}" --silent 2>&1); then
  echo "The state lists ${COUNT} managed resources; destroying them from ${INFRA_REPO_FULL}."
  out "run=true"
  out "skipped_with_state=false"
  exit 0
fi
if ! grep -q "HTTP 404" <<<"$OUT"; then
  echo "$OUT" >&2
  echo "::error::Could not query the infra repo '${INFRA_REPO_FULL}'" >&2
  exit 1
fi

echo "::warning::Infra repo '${INFRA_REPO_FULL}' not found while the state lists ${COUNT} managed resources — destroy skipped and the state kept. The sweep report lists what is left; delete it by hand, or restore the infra repo and re-run the teardown."
out "run=false"
out "skipped_with_state=true"
out "destroy_status=Skipped (infra repo not found; ${COUNT} resources in state)"
