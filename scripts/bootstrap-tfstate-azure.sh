#!/usr/bin/env bash
# bootstrap-tfstate-azure.sh
# Creates (idempotently) the Azure Storage Account used as Terraform remote backend.
# One storage account per subscription + application; one blob per environment inside it.
#
# Usage:
#   bootstrap-tfstate-azure.sh --app-name <name> --azure-subscription-id <id> \
#                              --azure-region <region> \
#                              [--principal-id <object-id> [--principal-type <ServicePrincipal|User|Group>]]
#
# --app-name, --azure-subscription-id and --azure-region are all required;
# there is no default region.
#
# --principal-id grants 'Storage Blob Data Contributor' on the storage account
# to that object ID: the platform's service principal in CI, or your own user
# (az ad signed-in-user show --query id -o tsv) for local runs. Role
# assignments need the principal's type; when --principal-type is omitted the
# script looks the object ID up in Entra to find out.
#
# The script ends by probing blob data access as the caller and waits, up to
# BOOTSTRAP_READY_TIMEOUT seconds (default 300), for a new role assignment to
# take effect, so tofu init can follow straight away.
#
# Outputs (stdout, last lines):
#   TFSTATE_RESOURCE_GROUP=rg-<app>-tfstate
#   TFSTATE_STORAGE_ACCOUNT=sttf<app12><sub8>
#   TFSTATE_CONTAINER=tfstate

set -euo pipefail

# ── Helpers ──────────────────────────────────────────────────────────────────

log()  { echo "[bootstrap-tfstate] $*" >&2; }
err()  { echo "[bootstrap-tfstate] ERROR: $*" >&2; exit 1; }
ok()   { echo "[bootstrap-tfstate] ✓ $*" >&2; }
skip() { echo "[bootstrap-tfstate] → $*" >&2; }

# ── Argument parsing ──────────────────────────────────────────────────────────

APP_NAME=""
AZURE_SUBSCRIPTION_ID=""
AZURE_REGION=""       # required — no default, see the check below
PRINCIPAL_ID=""      # optional: object ID to assign Storage Blob Data Contributor
PRINCIPAL_TYPE=""    # optional: ServicePrincipal | User | Group; detected when empty

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-name)              APP_NAME="$2";              shift 2 ;;
    --azure-subscription-id) AZURE_SUBSCRIPTION_ID="$2"; shift 2 ;;
    --azure-region)          AZURE_REGION="$2";          shift 2 ;;
    --principal-id)          PRINCIPAL_ID="$2";          shift 2 ;;
    --principal-type)        PRINCIPAL_TYPE="$2";        shift 2 ;;
    *) err "Unknown argument: $1" ;;
  esac
done

[[ -z "$APP_NAME"              ]] && err "--app-name is required"
[[ -z "$AZURE_SUBSCRIPTION_ID" ]] && err "--azure-subscription-id is required"
# No default region: the storage account is created wherever this points, and
# a silently-defaulted region puts the state backend somewhere nobody expects.
[[ -z "$AZURE_REGION"          ]] && err "--azure-region is required"

# ── Name derivation ───────────────────────────────────────────────────────────
# Storage account names: 3-24 chars, lowercase alphanumeric only, globally unique.
# Formula: sttf + first 12 chars of app_name (no hyphens) + first 8 chars of sub ID (no hyphens)
# Total: 4 + 12 + 8 = 24 chars exactly.

APP_SHORT=$(echo "$APP_NAME"              | tr -d '-' | tr '[:upper:]' '[:lower:]' | cut -c1-12)
SUB_SHORT=$(echo "$AZURE_SUBSCRIPTION_ID" | tr -d '-'                              | cut -c1-8)

STORAGE_ACCOUNT_NAME="sttf${APP_SHORT}${SUB_SHORT}"
RESOURCE_GROUP_NAME="rg-${APP_NAME}-tfstate"
CONTAINER_NAME="tfstate"

log "App name            : $APP_NAME"
log "Azure Subscription  : $AZURE_SUBSCRIPTION_ID"
log "Azure region        : $AZURE_REGION"
log "Resource group      : $RESOURCE_GROUP_NAME"
log "Storage account     : $STORAGE_ACCOUNT_NAME"
log "Container           : $CONTAINER_NAME"
[[ -n "$PRINCIPAL_ID" ]] && log "Principal ID  : $PRINCIPAL_ID"
if [[ -n "$PRINCIPAL_TYPE" ]]; then
  case "$PRINCIPAL_TYPE" in
    ServicePrincipal|User|Group) ;;
    *) err "--principal-type must be ServicePrincipal, User or Group (got '${PRINCIPAL_TYPE}')" ;;
  esac
  [[ -n "$PRINCIPAL_ID" ]] || err "--principal-type requires --principal-id"
fi

# ── Prerequisite check ────────────────────────────────────────────────────────

command -v az &>/dev/null || err "Azure CLI not found. Install from https://aka.ms/azure-cli"

# ── Set active subscription ───────────────────────────────────────────────────

log "Setting active subscription…"
az account set --subscription "$AZURE_SUBSCRIPTION_ID"
ok "Subscription set"

# ── Resource group ────────────────────────────────────────────────────────────

log "Checking resource group '$RESOURCE_GROUP_NAME'…"
if az group show --name "$RESOURCE_GROUP_NAME" --output none 2>/dev/null; then
  skip "Resource group already exists"
else
  log "Creating resource group…"
  az group create \
    --name      "$RESOURCE_GROUP_NAME" \
    --location  "$AZURE_REGION" \
    --tags      "managed-by=bootstrap-tfstate" "platform=platform-engineering" \
    --output    none
  ok "Resource group created"
fi

# ── Storage account ───────────────────────────────────────────────────────────

log "Checking storage account '$STORAGE_ACCOUNT_NAME'…"
if az storage account show \
     --name           "$STORAGE_ACCOUNT_NAME" \
     --resource-group "$RESOURCE_GROUP_NAME" \
     --output         none 2>/dev/null; then
  skip "Storage account already exists — enforcing security settings"
  ACCOUNT_EXISTS=true
else
  log "Creating storage account…"
  ACCOUNT_EXISTS=false
fi

if [[ "$ACCOUNT_EXISTS" == false ]]; then
  # Network: public endpoint open, but AAD-only auth (allow-shared-key-access=false)
  # is the security boundary. A firewall (--default-action Deny) would block
  # GitHub-hosted runners (no fixed egress IPs) and any operator running this
  # script from outside Azure. Use Private Endpoint + self-hosted runner if
  # stronger network isolation is required.
  #
  # TLS floor stays at 1.2 by platform constraint, NOT by choice: Azure Storage
  # does not support a 1.3 floor ("TLS1_3 is not yet supported. Microsoft
  # recommends setting MinimumTlsVersion to TLS1_2"). `TLS1_3` is accepted by
  # the CLI's argument enum but is not enforceable by the service, so setting it
  # would buy a false sense of compliance. The AWS bootstrap enforces 1.3 via
  # its bucket policy, matching the ALB listener policy; raise this to match
  # once Azure Storage supports it.
  az storage account create \
    --name                      "$STORAGE_ACCOUNT_NAME" \
    --resource-group            "$RESOURCE_GROUP_NAME" \
    --location                  "$AZURE_REGION" \
    --sku                       Standard_LRS \
    --kind                      StorageV2 \
    --access-tier               Hot \
    --min-tls-version           TLS1_2 \
    --https-only                true \
    --allow-blob-public-access  false \
    --allow-shared-key-access   false \
    --tags                      "managed-by=bootstrap-tfstate" "platform=platform-engineering" \
    --output none
  ok "Storage account created"
fi

# Enforce security settings idempotently (catches existing accounts created without them)
log "Enforcing storage account security settings…"
az storage account update \
  --name                      "$STORAGE_ACCOUNT_NAME" \
  --resource-group            "$RESOURCE_GROUP_NAME" \
  --min-tls-version           TLS1_2 \
  --https-only                true \
  --allow-blob-public-access  false \
  --allow-shared-key-access   false \
  --default-action            Allow \
  --output                    none
ok "Security settings enforced"

# ── Blob versioning + soft-delete (state recovery) ────────────────────────────

log "Configuring blob versioning and soft-delete…"
az storage account blob-service-properties update \
  --account-name                      "$STORAGE_ACCOUNT_NAME" \
  --resource-group                    "$RESOURCE_GROUP_NAME" \
  --enable-versioning                 true \
  --enable-delete-retention           true \
  --delete-retention-days             30 \
  --enable-container-delete-retention true \
  --container-delete-retention-days   7 \
  --output none
ok "Versioning and soft-delete configured (30-day retention)"

# ── Container ─────────────────────────────────────────────────────────────────

log "Checking container '$CONTAINER_NAME'…"
# Note: --auth-mode login uses Azure AD on the data plane and requires
# 'Storage Blob Data Contributor' on the storage account (or higher scope).
# 'Contributor' on the control plane is NOT sufficient.
if ! CONTAINER_EXISTS=$(az storage container exists \
       --name         "$CONTAINER_NAME" \
       --account-name "$STORAGE_ACCOUNT_NAME" \
       --auth-mode    login \
       --query        "exists" \
       --output       tsv); then
  err "Failed to query container '$CONTAINER_NAME' on '$STORAGE_ACCOUNT_NAME'.
  Most likely cause: the calling principal lacks 'Storage Blob Data Contributor'
  on the storage account (data-plane role). The account is configured with
  --allow-shared-key-access=false, so AAD auth is mandatory.
  Fix: assign 'Storage Blob Data Contributor' at subscription or resource-group
  scope to the OIDC service principal, then re-run. See docs/setup-azure.md."
fi

if [[ "$CONTAINER_EXISTS" == "true" ]]; then
  skip "Container already exists"
else
  log "Creating container…"
  az storage container create \
    --name         "$CONTAINER_NAME" \
    --account-name "$STORAGE_ACCOUNT_NAME" \
    --auth-mode    login \
    --output       none
  ok "Container created"
fi

# ── RBAC – Storage Blob Data Contributor ─────────────────────────────────────

if [[ -n "$PRINCIPAL_ID" ]]; then
  SCOPE="/subscriptions/${AZURE_SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP_NAME}/providers/Microsoft.Storage/storageAccounts/${STORAGE_ACCOUNT_NAME}"
  ROLE="Storage Blob Data Contributor"

  log "Checking role assignment '${ROLE}' for principal '${PRINCIPAL_ID}'…"
  EXISTING=$(az role assignment list \
    --assignee "$PRINCIPAL_ID" \
    --role     "$ROLE" \
    --scope    "$SCOPE" \
    --query    "[0].id" \
    --output   tsv 2>/dev/null)

  if [[ -n "$EXISTING" ]]; then
    skip "Role assignment already exists"
  else
    if [[ -z "$PRINCIPAL_TYPE" ]]; then
      # The assignment call needs the principal type; resolve it from Entra.
      if az ad sp show --id "$PRINCIPAL_ID" --only-show-errors -o none 2>/dev/null; then
        PRINCIPAL_TYPE="ServicePrincipal"
      elif az ad user show --id "$PRINCIPAL_ID" --only-show-errors -o none 2>/dev/null; then
        PRINCIPAL_TYPE="User"
      elif az ad group show --group "$PRINCIPAL_ID" --only-show-errors -o none 2>/dev/null; then
        PRINCIPAL_TYPE="Group"
      else
        err "Could not determine the type of principal '${PRINCIPAL_ID}' (not a service principal, user or group visible to you); pass --principal-type explicitly"
      fi
      log "Principal type: ${PRINCIPAL_TYPE} (detected)"
    fi
    log "Assigning '${ROLE}'…"
    az role assignment create \
      --assignee-object-id      "$PRINCIPAL_ID" \
      --assignee-principal-type "$PRINCIPAL_TYPE" \
      --role                    "$ROLE" \
      --scope                   "$SCOPE" \
      --output                  none
    ok "Role assignment created"
  fi
fi

# ── Readiness ─────────────────────────────────────────────────────────────────
# The container steps above are authorized by a control-plane action that Owner
# and Contributor hold; the state backend lists and writes blobs, which needs
# the data role. Probe a blob data operation as the caller, waiting for a new
# role assignment to take effect.

READY_TIMEOUT="${BOOTSTRAP_READY_TIMEOUT:-300}"
READY_INTERVAL="${BOOTSTRAP_READY_INTERVAL:-15}"

caller_object_id() {
  local payload
  payload=$(az account get-access-token --resource https://storage.azure.com/ \
              --query accessToken --output tsv 2>/dev/null | cut -d. -f2 | tr '_-' '/+') || return 0
  while (( ${#payload} % 4 )); do payload+="="; done
  jq -Rr '@base64d | fromjson | .oid // empty' <<<"$payload" 2>/dev/null || true
}

log "Checking blob data access on '$STORAGE_ACCOUNT_NAME' as the caller…"
WAITED=0
while true; do
  if PROBE_ERR=$(az storage blob list \
                   --container-name "$CONTAINER_NAME" \
                   --account-name   "$STORAGE_ACCOUNT_NAME" \
                   --auth-mode      login \
                   --num-results    1 \
                   --output         none 2>&1); then
    break
  fi
  if ! grep -qE 'AuthorizationPermissionMismatch|AuthorizationFailure|403|required permissions' <<<"$PROBE_ERR"; then
    err "Blob data probe on '$STORAGE_ACCOUNT_NAME' failed: ${PROBE_ERR}"
  fi
  if (( WAITED >= READY_TIMEOUT )); then
    err "No blob data access on '$STORAGE_ACCOUNT_NAME' after ${READY_TIMEOUT}s.
  The role assignment exists but has not taken effect yet, or the caller holds
  no data role on the account. Re-run this script, or wait and run tofu init."
  fi
  log "Waiting for the data role to take effect (${WAITED}s of ${READY_TIMEOUT}s)…"
  sleep "$READY_INTERVAL"
  WAITED=$(( WAITED + READY_INTERVAL ))
done
ok "Blob data access confirmed for the caller"

if [[ -n "$PRINCIPAL_ID" ]]; then
  CALLER_ID=$(caller_object_id)
  if [[ "$CALLER_ID" != "$PRINCIPAL_ID" ]]; then
    log "Readiness confirmed for the caller only; principal '${PRINCIPAL_ID}' is not the caller and its access may still be propagating"
  fi
fi

# ── Output ────────────────────────────────────────────────────────────────────

log "Bootstrap complete."
echo "TFSTATE_RESOURCE_GROUP=${RESOURCE_GROUP_NAME}"
echo "TFSTATE_STORAGE_ACCOUNT=${STORAGE_ACCOUNT_NAME}"
echo "TFSTATE_CONTAINER=${CONTAINER_NAME}"
