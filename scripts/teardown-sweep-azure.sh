#!/usr/bin/env bash
# teardown-sweep-azure.sh — lists what is left of one environment on Azure
# after its teardown's destroy, as sweep JSON for teardown-report.sh. It only
# reads: nothing is deleted.
#
#   group    before the resource group is deleted: what destroy left in
#            rg-<app>-<env> (deleting the group removes it), and the group's
#            managed identities, whose grants live outside the group
#   outside  at the end of the teardown: what remains outside the group —
#            app registrations, custom hostname DNS records, and Key Vault
#            access policies and role assignments held by those identities
#
# Usage: teardown-sweep-azure.sh <group|outside> > sweep.json
#
# Inputs via environment:
#   APP_NAME, ENVIRONMENT  application and environment                (both)
#   PRINCIPALS_JSON        "principals" of the group phase's output   (outside)
#   MAIN_DOMAIN            root domain of the custom hostname, or empty (outside)
#   DNS_ZONE_RG            resource group of its zone; empty looks it up (outside)
#   DELETED_APP_IDS        app IDs this teardown already deleted, one per line;
#                          Entra can still list them for a while    (outside)
#
# Requires: az, jq.

set -euo pipefail

MODE="${1:-}"
case "$MODE" in
  group|outside) ;;
  *) echo "::error::Usage: teardown-sweep-azure.sh <group|outside>" >&2; exit 2 ;;
esac

: "${APP_NAME:?}" "${ENVIRONMENT:?}"
RG="rg-${APP_NAME}-${ENVIRONMENT}"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

add_item() {  # <file> <type> <name> <id> <delete>
  jq -nc --arg type "$2" --arg name "$3" --arg id "$4" --arg delete "$5" \
    '{type: $type, name: $name, id: $id, delete: $delete}' >> "$1"
}
err_text() { tr '\n' ' ' <"$WORK/err" | sed 's/ *$//'; }

# ── group ───────────────────────────────────────────────────────────────────
sweep_group() {
  local items="$WORK/group.ndjson" error="" exists="" resources="[]" identities="[]"
  : > "$items"

  if ! exists=$(az group exists --name "$RG" 2>"$WORK/err"); then
    error=$(err_text)
  elif [[ "$exists" == "true" ]]; then
    if ! resources=$(az resource list --resource-group "$RG" -o json 2>"$WORK/err"); then
      error=$(err_text); resources="[]"
    elif ! identities=$(az identity list --resource-group "$RG" \
                          --query "[].{name: name, principalId: principalId}" -o json 2>"$WORK/err"); then
      error=$(err_text); identities="[]"
    fi
    jq -c --arg rg "$RG" '.[] | {type, name, id,
        delete: "deleted with resource group \($rg)"}' <<<"$resources" >> "$items"
  fi

  jq -n --arg rg "$RG" --arg exists "$exists" --arg error "$error" \
    --argjson resources "$resources" --argjson identities "$identities" \
    --slurpfile items "$items" '
    {
      sections: [
        { title: "Resources in resource group \($rg)",
          note: (if $exists == "false" then "The resource group does not exist."
                 else "Listed before the group is deleted: what destroy did not remove. Deleting the group removes them." end),
          leftover: false, error: $error, items: $items }
      ],
      notes: [],
      principals: (
        ( [ $resources[] | select(.identity.principalId? != null)
            | {name, principalId: .identity.principalId} ]
          + $identities )
        | unique_by(.principalId))
    }'
}

# ── outside ─────────────────────────────────────────────────────────────────
sweep_app_registrations() {
  local items="$WORK/apps.ndjson" error="" name list
  : > "$items"
  for name in "app-${APP_NAME}-${ENVIRONMENT}" "app-${APP_NAME}-${ENVIRONMENT}-e2e"; do
    # --display-name is a prefix filter; the JMESPath filter makes it exact.
    if ! list=$(az ad app list --display-name "$name" \
                  --query "[?displayName=='${name}'].appId" -o tsv 2>"$WORK/err"); then
      error+="${name}: $(err_text) "
      continue
    fi
    while IFS= read -r app_id; do
      [[ -z "$app_id" ]] && continue
      grep -qxF "$app_id" <<<"${DELETED_APP_IDS:-}" && continue
      add_item "$items" "Entra app registration" "$name" "$app_id" "az ad app delete --id ${app_id}"
    done <<<"$list"
  done
  jq -n --arg error "${error% }" --slurpfile items "$items" \
    '{ title: "Entra app registrations", leftover: true, error: $error, items: $items }'
}

sweep_dns_records() {
  local items="$WORK/dns.ndjson" error="" zone_rg="${DNS_ZONE_RG:-}" zone_rgs records record="${APP_NAME}.${ENVIRONMENT}"
  : > "$items"
  if [[ -z "$zone_rg" ]]; then
    if ! zone_rgs=$(az network dns zone list --query "[?name=='${MAIN_DOMAIN}'].resourceGroup" -o tsv 2>"$WORK/err"); then
      error=$(err_text)
    elif [[ $(grep -c . <<<"$zone_rgs" || true) -gt 1 ]]; then
      error="several DNS zones named ${MAIN_DOMAIN}; pass dns_zone_resource_group_name"
    else
      zone_rg="$zone_rgs"
    fi
  fi

  if [[ -z "$error" && -n "$zone_rg" ]]; then
    if records=$(az network dns record-set list --resource-group "$zone_rg" --zone-name "$MAIN_DOMAIN" \
                   -o json 2>"$WORK/err"); then
      # The template's records carry app/environment metadata; the ACME
      # challenge TXT is written without it and goes by name.
      jq -c --arg app "$APP_NAME" --arg env "$ENVIRONMENT" --arg rec "$record" \
            --arg rg "$zone_rg" --arg zone "$MAIN_DOMAIN" '
        .[]
        | (.type | split("/") | last) as $t
        | select(
            (.name == "_acme-challenge.\($rec)" and $t == "TXT")
            or ((.name == $rec or .name == "asuid.\($rec)")
                and (.metadata.app // "") == $app and (.metadata.environment // "") == $env))
        | { type: "DNS \($t) record", name: "\(.name).\($zone)", id,
            delete: "az network dns record-set \($t | ascii_downcase) delete -g \($rg) -z \($zone) -n \(.name) --yes" }
      ' <<<"$records" >> "$items"
    else
      grep -qiE "NotFound|could not be found" "$WORK/err" || error=$(err_text)
    fi
  fi

  jq -n --arg error "$error" --arg zone "$MAIN_DOMAIN" --arg rec "$record" --slurpfile items "$items" '
    { title: "Public DNS records",
      note: "Records of `\($rec).\($zone)` tagged for this application and environment, and its ACME challenge record, in the zone outside the group.",
      leftover: true, error: $error, items: $items }'
}

sweep_identity_grants() {
  local items="$WORK/grants.ndjson" error="" vaults policies assignments name pid vault vault_rg
  : > "$items"
  local principals="${PRINCIPALS_JSON:-[]}"
  [[ -z "$principals" ]] && principals="[]"

  if [[ "$(jq 'length' <<<"$principals")" -gt 0 ]]; then
    if ! vaults=$(az keyvault list --query "[].{name: name, resourceGroup: resourceGroup}" -o json 2>"$WORK/err"); then
      error+="key vaults: $(err_text) "
      vaults="[]"
    fi
    while IFS=$'\t' read -r vault vault_rg; do
      [[ -z "$vault" ]] && continue
      # Vaults inside the group go with it.
      [[ "$(tr '[:upper:]' '[:lower:]' <<<"$vault_rg")" == "$(tr '[:upper:]' '[:lower:]' <<<"$RG")" ]] && continue
      if ! policies=$(az keyvault show --name "$vault" \
                        --query "properties.accessPolicies[].objectId" -o json 2>"$WORK/err"); then
        error+="${vault}: $(err_text) "
        continue
      fi
      jq -c --arg vault "$vault" --argjson principals "$principals" '
        (. // [])[] as $oid
        | $principals[] | select(.principalId == $oid)
        | { type: "Key Vault access policy", name: "\($vault) → \(.name)", id: $oid,
            delete: "az keyvault delete-policy --name \($vault) --object-id \($oid)" }
      ' <<<"$policies" >> "$items"
    done < <(jq -r '.[] | [.name, .resourceGroup] | @tsv' <<<"$vaults")

    while IFS=$'\t' read -r name pid; do
      [[ -z "$pid" ]] && continue
      if ! assignments=$(az role assignment list --all \
                           --query "[?principalId=='${pid}'].{id: id, role: roleDefinitionName, scope: scope}" \
                           -o json 2>"$WORK/err"); then
        error+="role assignments of ${name}: $(err_text) "
        continue
      fi
      jq -c --arg name "$name" --arg rg "$RG" '
        .[]
        | select(.scope | ascii_downcase | test("/resourcegroups/\($rg | ascii_downcase)(/|$)") | not)
        | { type: "Role assignment", name: "\(.role) on \(.scope) → \($name)", id,
            delete: "az role assignment delete --ids \(.id)" }
      ' <<<"$assignments" >> "$items"
    done < <(jq -r '.[] | [.name, .principalId] | @tsv' <<<"$principals")
  fi

  jq -n --arg error "${error% }" --argjson principals "$principals" --slurpfile items "$items" '
    { title: "Grants held by the group'"'"'s managed identities",
      note: (if ($principals | length) == 0 then "No managed identity was in the group when it was listed."
             else "Key Vault access policies and role assignments outside the group for: \([$principals[].name] | join(", ")). They outlive the identities and show as unknown principals." end),
      leftover: true, error: $error, items: $items }'
}

sweep_outside() {
  local sections="$WORK/sections.ndjson"
  : > "$sections"
  sweep_app_registrations >> "$sections"
  if [[ -n "${MAIN_DOMAIN:-}" ]]; then sweep_dns_records >> "$sections"; fi
  sweep_identity_grants >> "$sections"

  jq -n --arg app "$APP_NAME" --arg env "$ENVIRONMENT" --arg domain "${MAIN_DOMAIN:-}" \
    --slurpfile sections "$sections" '
    {
      sections: $sections,
      notes: ([
        "Resources the application created outside the group under other names are not listed.",
        "Key Vaults deleted with the group stay soft-deleted for their retention period by design (`az keyvault list-deleted`); they are not leftovers."
      ] + (if $domain == "" then ["No `main_domain` was given, so custom hostname DNS records were not checked."] else [] end))
    }'
}

case "$MODE" in
  group)   sweep_group ;;
  outside) sweep_outside ;;
esac
