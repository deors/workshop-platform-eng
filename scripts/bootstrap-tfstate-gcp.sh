#!/usr/bin/env bash
# bootstrap-tfstate-gcp.sh
# Creates (idempotently) the Cloud Storage bucket used as Terraform remote state
# backend. One bucket per GCP project + application; one prefix per environment
# inside it.
#
# This script is owned by the PLATFORM, not by any application template.
# Provisioning the state backend is a cross-cutting concern: every template must
# create state the same way, so templates must not carry their own copy. The
# labels written here are consumed by scripts/tag-app-resources-gcp.sh — keep
# them in sync when changing either side.
#
# Usage:
#   bootstrap-tfstate-gcp.sh --app-name <name> --gcp-project-id <project> \
#                            --gcp-region <region>
#
# All three flags are required; there is no default project or region.
#
# Outputs (stdout, last lines):
#   TFSTATE_BUCKET=tf-state-<app>-<project>
#   TFSTATE_REGION=<region>

set -euo pipefail

log()  { echo "[bootstrap-tfstate-gcp] $*" >&2; }
err()  { echo "[bootstrap-tfstate-gcp] ERROR: $*" >&2; exit 1; }
ok()   { echo "[bootstrap-tfstate-gcp] ✓ $*" >&2; }
skip() { echo "[bootstrap-tfstate-gcp] → $*" >&2; }

APP_NAME=""
GCP_PROJECT_ID=""
GCP_REGION=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-name)       APP_NAME="$2";       shift 2 ;;
    --gcp-project-id) GCP_PROJECT_ID="$2"; shift 2 ;;
    --gcp-region)     GCP_REGION="$2";     shift 2 ;;
    *) err "Unknown argument: $1" ;;
  esac
done

[[ -z "$APP_NAME"       ]] && err "--app-name is required"
[[ -z "$GCP_PROJECT_ID" ]] && err "--gcp-project-id is required"
# No default region: the bucket is created in whatever region is passed, and a
# silently-defaulted one puts the state backend somewhere nobody expects.
[[ -z "$GCP_REGION"     ]] && err "--gcp-region is required"

# The project ID is part of the bucket name, so it must also be a valid
# bucket-name fragment (this rejects project numbers and domain-scoped IDs).
[[ "$GCP_PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] \
  || err "--gcp-project-id '$GCP_PROJECT_ID' is not a project ID (6-30 chars, lowercase letters, digits and hyphens, starting with a letter)"
[[ "$GCP_REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] \
  || err "--gcp-region '$GCP_REGION' is not a region (e.g. europe-west1); zones and multi-regions are not accepted"

command -v gcloud &>/dev/null || err "Google Cloud CLI not found. Install from https://cloud.google.com/sdk/docs/install"

# Bucket name: tf-state-<app>-<project>
# Bucket names: 3-63 chars, lowercase alphanumeric and hyphens, globally unique.
# Project IDs are globally unique too, so the name cannot collide across
# projects; 9 + 20 + 1 + 30 = 60 chars at most.
APP_SHORT=$(echo "$APP_NAME" | tr '[:upper:]' '[:lower:]' | tr -d '_' | cut -c1-20)
BUCKET_NAME="tf-state-${APP_SHORT}-${GCP_PROJECT_ID}"
BUCKET_URL="gs://${BUCKET_NAME}"

log "App name      : $APP_NAME"
log "GCP project   : $GCP_PROJECT_ID"
log "GCP region    : $GCP_REGION"
log "State bucket  : $BUCKET_NAME"

# ── Cloud Storage bucket ──────────────────────────────────────────────────────

log "Checking bucket '$BUCKET_NAME'…"
if LOCATION=$(gcloud storage buckets describe "$BUCKET_URL" \
                --project "$GCP_PROJECT_ID" --format='value(location)' 2>&1); then
  # Locations come back upper-case (EUROPE-WEST1). A bucket cannot be moved, so
  # a mismatch means the region input changed after the first bootstrap.
  LOCATION_LC=$(echo "$LOCATION" | tr '[:upper:]' '[:lower:]')
  [[ "$LOCATION_LC" == "$GCP_REGION" ]] \
    || err "Bucket already exists in '$LOCATION_LC', not '$GCP_REGION'. Bucket locations are immutable: re-run with --gcp-region $LOCATION_LC, or migrate the state to a new bucket"
  skip "Bucket already exists"
elif grep -qiE '404|not found' <<<"$LOCATION"; then
  log "Creating bucket…"
  gcloud storage buckets create "$BUCKET_URL" \
    --project "$GCP_PROJECT_ID" \
    --location "$GCP_REGION" \
    --default-storage-class STANDARD \
    --uniform-bucket-level-access \
    --public-access-prevention \
    >/dev/null
  ok "Bucket created"
elif grep -qiE '403|permission|denied' <<<"$LOCATION"; then
  err "Cannot read bucket '$BUCKET_NAME': the caller lacks storage.buckets.get on project '$GCP_PROJECT_ID', or the name is held by another project. Details: $LOCATION"
else
  err "Could not check bucket '$BUCKET_NAME': $LOCATION"
fi

# Settings are re-applied on every run so a bucket created or changed by hand
# converges to the baseline. Cloud Storage serves HTTPS only and encrypts at
# rest by default, so there is no transport or encryption setting to enforce.
#
# Labels merge with existing ones (--update-labels), so labels added later by
# scripts/tag-app-resources-gcp.sh survive a re-run. `environment=tfstate` lets
# that script discover the bucket: one bucket serves every environment, so it
# cannot carry dev/staging/prod.
log "Enforcing bucket security settings and labels…"
gcloud storage buckets update "$BUCKET_URL" \
  --project "$GCP_PROJECT_ID" \
  --versioning \
  --uniform-bucket-level-access \
  --public-access-prevention \
  --update-labels "managed-by=bootstrap-tfstate,platform=platform-engineering,application=${APP_NAME},environment=tfstate" \
  >/dev/null
ok "Versioning, uniform bucket-level access and public access prevention enabled"
ok "Labels applied (existing labels preserved)"

# ── Output ────────────────────────────────────────────────────────────────────
echo ""
echo "TFSTATE_BUCKET=${BUCKET_NAME}"
echo "TFSTATE_REGION=${GCP_REGION}"
echo ""
log "Bootstrap complete. Run tofu init with:"
log "  -backend-config=\"bucket=${BUCKET_NAME}\""
log "  -backend-config=\"prefix=<environment>\""
