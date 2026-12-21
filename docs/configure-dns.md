---
title: Configure DNS for Azure custom hostnames
---

[← back to home](index.md)

Creates the public **Azure DNS zone** that the Azure template needs to serve
each environment on its own hostname, `<app_name>.<environment>.<main_domain>`,
and makes the zone resolve on the internet. Skip this guide when the apps can
keep their default `*.azurewebsites.net` hostnames.

The template writes its DNS records, and the Let's Encrypt DNS-01 challenge
for the certificate, through Azure DNS. It needs an Azure DNS zone for
`main_domain`. A zone hosted elsewhere, such as a Route 53 hosted zone, cannot
be used directly.

You do not need a new domain, though. You can **delegate a subdomain** of a
domain you already have to Azure DNS: create an Azure zone for, say,
`az.example.com`, and add one `NS` record named `az` in the parent zone,
pointing at Azure's name servers. Lookups for anything under `az.example.com`
are then answered by Azure DNS, and the rest of the domain stays where it is.
The registrar is not touched, and names outside the subdomain, such as apps
served on another cloud under `example.com`, are unaffected. The apps are
then provisioned with `main_domain=az.example.com` and served at
`<app>.<env>.az.example.com`.

This guide covers a parent zone in **Route 53**, with commands for every step.
For a parent zone at another DNS provider, step 5 is replaced by adding the
same `NS` record in that provider's console. To use a whole domain instead of
a subdomain, set the domain's name servers at the registrar to the four Azure
name servers from step 3 and skip step 5.

> **Do the [Azure setup](setup-azure.md) first.** The zone goes in the
> platform subscription; the platform identity's subscription-scope
> `Contributor` role already covers writing its records.

## Prerequisites

| Tool | Notes |
|------|-------|
| `az` | signed in to the platform tenant and subscription |
| `aws` | signed in to the account that hosts the parent zone (step 4 checks it is the platform account; adjust the check if the parent zone lives elsewhere) |
| `gh` | reads the platform's `PROVISION_*` repository variables |
| `jq`, `dig` | build the Route 53 change and check resolution |

The commands work in **zsh** (the macOS default) and in **bash**. Each step
defines a shell function and calls it: paste the whole block. A failed check
stops that step with `return 1` instead of `exit`, which would close an
interactive terminal. Variables are written as `${VAR}`, because zsh reads
`$VAR:x` as a modifier when a colon follows.

## Step 1 — Set the variables

```bash
[ -n "${ZSH_VERSION}" ] && setopt interactive_comments

export DOMAIN=example.com
export SUBDOMAIN=az
export ZONE="${SUBDOMAIN}.${DOMAIN}"
export ZONE_RG=rg-platform-dns
export PLATFORM_REPO=<org>/<platform-repo>

mask() { printf '%s…%s' "$(printf '%s' "$1" | cut -c1-4)" "$(printf '%s' "$1" | rev | cut -c1-4 | rev)"; }
```

`DOMAIN` is the parent zone. `interactive_comments` lets an interactive zsh
accept the `#` comments in pasted blocks. `mask` prints the first and last
four characters of an identifier, enough to compare it without showing all of
it.

## Step 2 — Check the Azure session

With several tenants or subscriptions, a refreshed login can land in another
one. Compare the session with the platform's configuration
before changing anything:

```bash
check_azure() {
  local exp_t exp_s act t s
  exp_t=$(gh variable get PROVISION_AZURE_TENANT_ID -R "${PLATFORM_REPO}") || return 1
  exp_s=$(gh variable get PROVISION_AZURE_SUBSCRIPTION_ID -R "${PLATFORM_REPO}") || return 1
  act=$(az account show --query "[tenantId,id]" -o tsv) || { echo "Azure session error — run az login"; return 1; }
  t=$(printf '%s\n' "${act}" | sed -n 1p); s=$(printf '%s\n' "${act}" | sed -n 2p)
  echo "tenant $(mask "${t}")  subscription $(mask "${s}")"
  if [ "${t}" = "${exp_t}" ] && [ "${s}" = "${exp_s}" ]; then
    echo "MATCH"
  else
    echo "MISMATCH — stop here"; return 1
  fi
}
check_azure
```

## Step 3 — Create the Azure DNS zone

```bash
create_zone() {
  check_azure || return 1
  az group create --name "${ZONE_RG}" --location westeurope -o none || return 1
  az network dns zone create --resource-group "${ZONE_RG}" --name "${ZONE}" -o none || return 1
  az network dns zone show --resource-group "${ZONE_RG}" --name "${ZONE}" --query nameServers -o tsv
}
create_zone
```

It prints the zone's four name servers, like `ns1-0X.azure-dns.com.`. DNS
zones are global; the location applies only to the resource group. Any
resource group in the platform subscription works. When the zone's name is
unique in the subscription, the template finds it by name and
`dns_zone_resource_group_name` can stay empty.

## Step 4 — Check the AWS session

```bash
check_aws() {
  local exp_a act_a
  exp_a=$(gh variable get PROVISION_AWS_ROLE_ARN -R "${PLATFORM_REPO}" | cut -d: -f5)
  act_a=$(aws sts get-caller-identity --query Account --output text) || { echo "AWS session expired — sign in again"; return 1; }
  echo "account $(mask "${act_a}")"
  if [ -n "${exp_a}" ] && [ "${act_a}" = "${exp_a}" ]; then
    echo "MATCH"
  else
    echo "MISMATCH — stop here"; return 1
  fi
}
check_aws
```

## Step 5 — Delegate the subdomain from Route 53

### 5a. Find the parent zone and check for conflicts

```bash
find_hosted_zone() {
  check_aws || return 1
  HZ_ID=$(aws route53 list-hosted-zones-by-name --dns-name "${DOMAIN}" \
    --query "HostedZones[?Name=='${DOMAIN}.' && Config.PrivateZone==\`false\`].Id" --output text) || return 1
  case "${HZ_ID}" in
    ""|None|*$'\t'*) echo "Expected exactly one public zone for ${DOMAIN}, got '${HZ_ID}'"; return 1 ;;
  esac
  export HZ_ID
  echo "Route 53 zone: ${HZ_ID}"
  echo "Existing records under ${ZONE} (should be empty):"
  aws route53 list-resource-record-sets --hosted-zone-id "${HZ_ID}" \
    --query "ResourceRecordSets[?ends_with(Name, '.${ZONE}.') || Name=='${ZONE}.'].[Name,Type]" --output text
}
find_hosted_zone
```

Route 53 is a global service, so no `--region` is needed. If the parent zone
already holds records under the subdomain, stop: they would stop resolving
once the subdomain is delegated. Choose another subdomain or move them first.

### 5b. Add the NS record

```bash
delegate_subdomain() {
  local ns batch change_id
  [ -n "${HZ_ID}" ] || { echo "Run find_hosted_zone first"; return 1; }
  ns=$(az network dns zone show --resource-group "${ZONE_RG}" --name "${ZONE}" --query nameServers -o json) || return 1
  batch=$(mktemp) || return 1
  jq -n --arg name "${ZONE}." --argjson ns "${ns}" '{
    Comment: "Delegate subdomain to Azure DNS",
    Changes: [{ Action: "UPSERT", ResourceRecordSet: {
      Name: $name, Type: "NS", TTL: 300,
      ResourceRecords: ($ns | map({ Value: . })) } }]
  }' > "${batch}" || return 1
  cat "${batch}"
  change_id=$(aws route53 change-resource-record-sets --hosted-zone-id "${HZ_ID}" \
    --change-batch "file://${batch}" --query ChangeInfo.Id --output text) || return 1
  aws route53 wait resource-record-sets-changed --id "${change_id}" || return 1
  echo "Delegation applied"
}
delegate_subdomain
```

## Step 6 — Allow Let's Encrypt in CAA

When the subdomain has no CAA record, certificate authorities check the
parent domain's. If the parent restricts issuance, for example to
`amazon.com` for AWS Certificate Manager, Let's Encrypt refuses to issue the
certificate. Check:

```bash
dig +short CAA "${DOMAIN}"
```

Empty output means there is nothing to do. When records are listed, allow
Let's Encrypt in the Azure zone only, which leaves the parent's policy
untouched:

```bash
az network dns record-set caa add-record --resource-group "${ZONE_RG}" --zone-name "${ZONE}" \
  --record-set-name @ --flags 0 --tag issue --value letsencrypt.org -o none
```

## Step 7 — Check public resolution

```bash
test_delegation() {
  echo "NS through a public resolver:"
  dig +short NS "${ZONE}" @8.8.8.8
  az network dns record-set txt add-record --resource-group "${ZONE_RG}" --zone-name "${ZONE}" \
    --record-set-name delegation-test --value ok -o none || return 1
  sleep 30
  echo "Test record (expect \"ok\"):"
  dig +short TXT "delegation-test.${ZONE}" @8.8.8.8
  az network dns record-set txt delete --resource-group "${ZONE_RG}" --zone-name "${ZONE}" \
    --name delegation-test --yes
}
test_delegation
```

The zone is ready when the NS query lists the four `azure-dns` name servers
and the test record prints `"ok"`. If either is empty, wait a minute and run
`test_delegation` again.

Provision with `main_domain` set to the zone name (`az.example.com`), and
pass the same value to the drift sweep and the delete workflows. See *Custom
hostname on your own domain* in the [Azure setup guide](setup-azure.md).

## Removing the zone

Tear down every application provisioned with the domain first. Then remove
the delegation and the zone. The `DELETE` change must carry the same values
as the record, which is why it is rebuilt from the zone's name servers:

```bash
undelegate_and_delete() {
  local ns batch change_id
  find_hosted_zone || return 1
  ns=$(az network dns zone show --resource-group "${ZONE_RG}" --name "${ZONE}" --query nameServers -o json) || return 1
  batch=$(mktemp) || return 1
  jq -n --arg name "${ZONE}." --argjson ns "${ns}" '{
    Changes: [{ Action: "DELETE", ResourceRecordSet: {
      Name: $name, Type: "NS", TTL: 300,
      ResourceRecords: ($ns | map({ Value: . })) } }]
  }' > "${batch}" || return 1
  change_id=$(aws route53 change-resource-record-sets --hosted-zone-id "${HZ_ID}" \
    --change-batch "file://${batch}" --query ChangeInfo.Id --output text) || return 1
  aws route53 wait resource-record-sets-changed --id "${change_id}" || return 1
  check_azure || return 1
  az network dns zone delete --resource-group "${ZONE_RG}" --name "${ZONE}" --yes || return 1
  az group delete --name "${ZONE_RG}" --yes
}
```

The block only defines the function. Call `undelegate_and_delete` when you
are done with the zone.
