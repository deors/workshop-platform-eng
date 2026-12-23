#!/usr/bin/env bash
# trigger-provision-azure.sh
# Fire the Azure - Provision & Reconcile Application Resources workflow via
# the GitHub `repository_dispatch` trigger. Each value can come from a CLI
# flag, or from the equivalent upper-case env var if the flag is omitted.
# Missing required values produce an error with the expected syntax.
#
# The target repository (where the workflow lives) is auto-detected from the
# current git remote via `gh repo view`. Override with --repo.
#
# Requires: `gh` authenticated (`gh auth login`) and `jq`.

set -euo pipefail

usage() {
  cat <<'USAGE' >&2
Usage:
  scripts/trigger-provision-azure.sh [flags]

Required (flag OR env var):
  --app-name              <name>                    APP_NAME
  --environment           <dev|staging|prod|all>    ENVIRONMENT
  --infra-template-repo   <owner/name>              INFRA_TEMPLATE_REPO
  --container-image       <ref>                     CONTAINER_IMAGE
                                                      (e.g. deors/template-helloworld-express:sha-af53b68,
                                                       WITHOUT the registry host. No default — the right
                                                       image is coupled to the app archetype. Ignored on
                                                       reconcile runs)

Optional:
  --azure-tenant-id         <guid>        AZURE_TENANT_ID
                                            (falls back to the PROVISION_AZURE_TENANT_ID
                                             repository variable — the organization
                                             default; a flag always overrides it)
  --azure-subscription-id   <guid>        AZURE_SUBSCRIPTION_ID
                                            (falls back to PROVISION_AZURE_SUBSCRIPTION_ID)
  --azure-client-id         <guid>        AZURE_CLIENT_ID
                                            (falls back to PROVISION_AZURE_CLIENT_ID)
  --azure-region            <region>      AZURE_REGION
                                            (falls back to PROVISION_AZURE_REGION)
  --main-domain             <domain>      MAIN_DOMAIN
                                            (root domain of an existing public Azure
                                             DNS zone; each environment is also served
                                             at <app>.<env>.<domain>. Default: empty —
                                             default *.azurewebsites.net hostname only)
  --dns-zone-resource-group <name>        DNS_ZONE_RESOURCE_GROUP
                                            (resource group of that zone; default:
                                             empty — the zone is looked up by name)
  --app-template-repo       <owner/name>  APP_TEMPLATE_REPO
                                            (default: empty — provisions
                                             infrastructure only, no app repo)
  --infra-template-ref      <ref>         INFRA_TEMPLATE_REF
                                            (tag, branch or SHA pinning the infra
                                             template; default: its default branch)
  --app-template-ref        <ref>         APP_TEMPLATE_REF
                                            (same, for the app template)
  --container-registry-url  <url>         CONTAINER_REGISTRY_URL
                                            (registry host for the image;
                                             default: ghcr.io, applied workflow-side)
  --azure-registry-username-secret-id <id>
                                          AZURE_REGISTRY_USERNAME_SECRET_ID
                                            (resource ID of the Key Vault secret holding
                                             the registry username, /subscriptions/<sub>/
                                             resourceGroups/<rg>/providers/
                                             Microsoft.KeyVault/vaults/<vault>/secrets/<name>;
                                             pass together with the password secret ID,
                                             same vault; falls back to
                                             PROVISION_AZURE_REGISTRY_USERNAME_SECRET_ID,
                                             except for *.azurecr.io images)
  --azure-registry-password-secret-id <id>
                                          AZURE_REGISTRY_PASSWORD_SECRET_ID
                                            (resource ID of the Key Vault secret holding
                                             the registry token; falls back to
                                             PROVISION_AZURE_REGISTRY_PASSWORD_SECRET_ID,
                                             except for *.azurecr.io images.
                                             The values are stored in the vault out of
                                             band, never passed here)
  --azure-registry-resource-group <name>  AZURE_REGISTRY_RESOURCE_GROUP
                                            (resource group of the *.azurecr.io registry
                                             pulled with the managed identity; default:
                                             empty — the app's own resource group)
  --ci-workflow-file        <name>        CI_WORKFLOW_FILE
                                            (default: ci.yml)
  --repo                    <owner/name>  PLATFORM_REPO
                                            (default: auto-detected from git remote)

For help:
  -h, --help

Example:
  scripts/trigger-provision-azure.sh \
    --app-name               test-webapp \
    --environment            dev \
    --azure-tenant-id        11111111-1111-1111-1111-111111111111 \
    --azure-subscription-id  22222222-2222-2222-2222-222222222222 \
    --azure-client-id        00000000-0000-0000-0000-000000000000 \
    --azure-region           westeurope \
    --infra-template-repo    deors/template-terraform-azure-webapp \
    --app-template-repo      deors/template-helloworld-express \
    --container-image        deors/template-helloworld-express:sha-af53b68
USAGE
}

# ── CLI parsing ──────────────────────────────────────────────────────────────
# Pre-seed each variable from its env var (if set). CLI flags override them.
APP_NAME="${APP_NAME:-}"
ENVIRONMENT="${ENVIRONMENT:-}"
AZURE_TENANT_ID="${AZURE_TENANT_ID:-}"
AZURE_SUBSCRIPTION_ID="${AZURE_SUBSCRIPTION_ID:-}"
AZURE_CLIENT_ID="${AZURE_CLIENT_ID:-}"
AZURE_REGION="${AZURE_REGION:-}"
MAIN_DOMAIN="${MAIN_DOMAIN:-}"
DNS_ZONE_RESOURCE_GROUP="${DNS_ZONE_RESOURCE_GROUP:-}"
INFRA_TEMPLATE_REPO="${INFRA_TEMPLATE_REPO:-}"
INFRA_TEMPLATE_REF="${INFRA_TEMPLATE_REF:-}"
APP_TEMPLATE_REPO="${APP_TEMPLATE_REPO:-}"
APP_TEMPLATE_REF="${APP_TEMPLATE_REF:-}"
CONTAINER_IMAGE="${CONTAINER_IMAGE:-}"
CONTAINER_REGISTRY_URL="${CONTAINER_REGISTRY_URL:-}"
AZURE_REGISTRY_USERNAME_SECRET_ID="${AZURE_REGISTRY_USERNAME_SECRET_ID:-}"
AZURE_REGISTRY_PASSWORD_SECRET_ID="${AZURE_REGISTRY_PASSWORD_SECRET_ID:-}"
AZURE_REGISTRY_RESOURCE_GROUP="${AZURE_REGISTRY_RESOURCE_GROUP:-}"
CI_WORKFLOW_FILE="${CI_WORKFLOW_FILE:-}"
PLATFORM_REPO="${PLATFORM_REPO:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-name)               APP_NAME="$2";               shift 2 ;;
    --environment)            ENVIRONMENT="$2";            shift 2 ;;
    --azure-tenant-id)        AZURE_TENANT_ID="$2";        shift 2 ;;
    --azure-subscription-id)  AZURE_SUBSCRIPTION_ID="$2";  shift 2 ;;
    --azure-client-id)        AZURE_CLIENT_ID="$2";        shift 2 ;;
    --azure-region)           AZURE_REGION="$2";           shift 2 ;;
    --main-domain)            MAIN_DOMAIN="$2";            shift 2 ;;
    --dns-zone-resource-group) DNS_ZONE_RESOURCE_GROUP="$2"; shift 2 ;;
    --infra-template-repo)    INFRA_TEMPLATE_REPO="$2";    shift 2 ;;
    --infra-template-ref)     INFRA_TEMPLATE_REF="$2";     shift 2 ;;
    --app-template-repo)      APP_TEMPLATE_REPO="$2";      shift 2 ;;
    --app-template-ref)       APP_TEMPLATE_REF="$2";       shift 2 ;;
    --container-image)        CONTAINER_IMAGE="$2";        shift 2 ;;
    --container-registry-url) CONTAINER_REGISTRY_URL="$2"; shift 2 ;;
    --azure-registry-username-secret-id) AZURE_REGISTRY_USERNAME_SECRET_ID="$2"; shift 2 ;;
    --azure-registry-password-secret-id) AZURE_REGISTRY_PASSWORD_SECRET_ID="$2"; shift 2 ;;
    --azure-registry-resource-group) AZURE_REGISTRY_RESOURCE_GROUP="$2"; shift 2 ;;
    --ci-workflow-file)       CI_WORKFLOW_FILE="$2";       shift 2 ;;
    --repo)                   PLATFORM_REPO="$2";          shift 2 ;;
    -h|--help)                usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

# ── Required-value check ─────────────────────────────────────────────────────
# app_template_repo is NOT required: omitting it provisions infrastructure only,
# matching the workflow's `with_app_repo` behaviour.
MISSING=()
[[ -z "$APP_NAME"              ]] && MISSING+=("--app-name / APP_NAME")
[[ -z "$ENVIRONMENT"           ]] && MISSING+=("--environment / ENVIRONMENT")
[[ -z "$INFRA_TEMPLATE_REPO"   ]] && MISSING+=("--infra-template-repo / INFRA_TEMPLATE_REPO")
[[ -z "$CONTAINER_IMAGE"       ]] && MISSING+=("--container-image / CONTAINER_IMAGE")

if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "ERROR: missing required value(s):" >&2
  printf '  - %s\n' "${MISSING[@]}" >&2
  echo >&2
  usage
  exit 2
fi

# ── Tooling check ────────────────────────────────────────────────────────────
command -v gh >/dev/null || { echo "ERROR: gh CLI not installed (https://cli.github.com)" >&2; exit 1; }
command -v jq >/dev/null || { echo "ERROR: jq not installed" >&2; exit 1; }

# ── Auto-detect the target repo when not provided ────────────────────────────
if [[ -z "$PLATFORM_REPO" ]]; then
  PLATFORM_REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)
fi
if [[ -z "$PLATFORM_REPO" ]]; then
  echo "ERROR: could not detect platform repo from git remote; pass --repo or set PLATFORM_REPO" >&2
  exit 1
fi

# ── Build the client_payload (omit empty optional fields) ────────────────────
# Omitted keys let the workflow apply its own defaults; sending them as empty
# strings would instead override those defaults with nothing.
PAYLOAD=$(jq -nc \
  --arg app        "$APP_NAME" \
  --arg env        "$ENVIRONMENT" \
  --arg tid        "$AZURE_TENANT_ID" \
  --arg sub        "$AZURE_SUBSCRIPTION_ID" \
  --arg cid        "$AZURE_CLIENT_ID" \
  --arg region     "$AZURE_REGION" \
  --arg domain     "$MAIN_DOMAIN" \
  --arg zone_rg    "$DNS_ZONE_RESOURCE_GROUP" \
  --arg infra_tmpl "$INFRA_TEMPLATE_REPO" \
  --arg infra_ref  "$INFRA_TEMPLATE_REF" \
  --arg app_tmpl   "$APP_TEMPLATE_REPO" \
  --arg app_ref    "$APP_TEMPLATE_REF" \
  --arg image      "$CONTAINER_IMAGE" \
  --arg reg        "$CONTAINER_REGISTRY_URL" \
  --arg reg_user   "$AZURE_REGISTRY_USERNAME_SECRET_ID" \
  --arg reg_pass   "$AZURE_REGISTRY_PASSWORD_SECRET_ID" \
  --arg reg_rg     "$AZURE_REGISTRY_RESOURCE_GROUP" \
  --arg ci         "$CI_WORKFLOW_FILE" \
  '{
    event_type:     "azure-provision-infrastructure",
    client_payload: ({
      app_name:              $app,
      environment:           $env,
      infra_template_repo:   $infra_tmpl,
      container_image:       $image
    }
    + (if $tid       != "" then {azure_tenant_id:        $tid}       else {} end)
    + (if $sub       != "" then {azure_subscription_id:  $sub}       else {} end)
    + (if $cid       != "" then {azure_client_id:        $cid}       else {} end)
    + (if $region    != "" then {azure_region:           $region}    else {} end)
    + (if $domain    != "" then {main_domain:            $domain}    else {} end)
    + (if $zone_rg   != "" then {dns_zone_resource_group_name: $zone_rg} else {} end)
    + (if $infra_ref != "" then {infra_template_ref:     $infra_ref} else {} end)
    + (if $app_tmpl  != "" then {app_template_repo:      $app_tmpl}  else {} end)
    + (if $app_ref   != "" then {app_template_ref:       $app_ref}   else {} end)
    + (if $reg       != "" then {container_registry_url: $reg}       else {} end)
    + (if $reg_user  != "" then {azure_registry_username_secret_id: $reg_user} else {} end)
    + (if $reg_pass  != "" then {azure_registry_password_secret_id: $reg_pass} else {} end)
    + (if $reg_rg    != "" then {azure_registry_resource_group_name: $reg_rg} else {} end)
    + (if $ci        != "" then {ci_workflow_file:       $ci}        else {} end))
  }')

# ── Dispatch ─────────────────────────────────────────────────────────────────
echo "Dispatching 'azure-provision-infrastructure' to ${PLATFORM_REPO}…"
if [[ -z "$APP_TEMPLATE_REPO" ]]; then
  echo "  (no --app-template-repo: provisioning infrastructure only)"
fi
echo "$PAYLOAD" | gh api \
  --method POST \
  -H "Accept: application/vnd.github+json" \
  "repos/${PLATFORM_REPO}/dispatches" \
  --input -

echo
echo "✓ Dispatched. The workflow run will appear shortly at:"
echo "  https://github.com/${PLATFORM_REPO}/actions/workflows/provision-infrastructure.yml"
