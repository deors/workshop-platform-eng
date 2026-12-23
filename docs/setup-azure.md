---
title: Setup Guide for Azure
---

[← back to home](index.md)

Wires this platform to an **Azure subscription**: the identity it authenticates
with, the permissions it needs, and the storage account that holds Terraform
state. When you finish, the platform is ready for its first
`Azure - Provision & Reconcile Application Resources` run.

> **Do the [GitHub setup](setup-github.md) first.** This guide assumes the
> repository is already on GitHub and its `dev` / `staging` / `prod`
> Environments exist — the federated credentials below are scoped to that
> repository slug and those environment names.

It assumes you have **Owner** rights on the target Azure subscription.

## What you'll end up with

- An Azure App Registration + Service Principal authenticated to GitHub via
  OIDC — **no client secrets stored anywhere**.
- Four federated credentials covering the bootstrap workflow and the three
  per-environment plan jobs.
- The Service Principal granted the minimum RBAC roles needed to bootstrap
  state storage and plan infrastructure changes.

Estimated time: **10–15 minutes** the first time.

---

## Prerequisites

Tooling on your workstation, on top of what the GitHub guide lists:

| Tool | Minimum version | Notes |
|------|-----------------|-------|
| `az` | 2.60 | App Registration + RBAC + federated credentials |
| `jq` (optional) | 1.6 | Useful for inspecting `az` output |

Azure access:

- An existing Azure subscription where you have the **Owner** role (required
  to create role assignments at subscription scope).
- The subscription is registered with **Microsoft.Web**, **Microsoft.Storage**,
  **Microsoft.Network**, **Microsoft.OperationalInsights**, and
  **Microsoft.Insights** providers. They're registered by default in most
  subscriptions; if you hit `MissingSubscriptionRegistration` later, run
  `az provider register --namespace <namespace>`.
- Optional: a **public Azure DNS zone** for your own domain, only if the apps
  should be served on `<app_name>.<environment>.<domain>`. See *Custom
  hostname on your own domain* in step 3.

---

## Step 1 — Create the Azure App Registration

```bash
# Sign in to the right tenant if you have several
az login

# Make sure you're operating against the intended subscription
az account set --subscription "<your-subscription-id-or-name>"

# Create the App Registration
az ad app create --display-name "sp-platform-eng-github"

# Capture the appId — this is the value you'll pass as `azure_client_id`
APP_ID=$(az ad app list \
  --display-name "sp-platform-eng-github" \
  --query "[0].appId" -o tsv)

# Create the matching Service Principal in your tenant
az ad sp create --id "$APP_ID"

# Capture the SP object ID — needed for RBAC role assignments
SP_OBJECT_ID=$(az ad sp show --id "$APP_ID" --query id -o tsv)

# Capture the tenant ID — you'll pass this as `azure_tenant_id`
TENANT_ID=$(az account show --query tenantId -o tsv)

# Capture the subscription ID — you'll pass this as `azure_subscription_id`
SUBSCRIPTION_ID=$(az account show --query id -o tsv)

cat <<EOF

Save these three values — you'll feed them to the workflow as inputs:

  azure_tenant_id : $TENANT_ID
  azure_subscription_id : $SUBSCRIPTION_ID
  azure_client_id : $APP_ID

  (SP object ID, only used in the next steps: $SP_OBJECT_ID)
EOF
```

> **Tip.** The App Registration's `appId` and the Service Principal's
> `objectId` are different identifiers. RBAC assignments and federated
> credentials work with the SP. Keep both handy.

---

## Step 2 — Configure federated credentials (OIDC)

The workflows authenticate to Azure with short-lived OIDC tokens issued by
GitHub Actions. Azure validates each token against a **federated credential**
on the App Registration. The token's `subject` claim must match exactly.

You need **four** credentials because two different subject formats apply:

| Credential | Used by | Subject |
|------------|---------|---------|
| Branch-scoped | every job in `provision-infrastructure.yml` **without** an `environment:` key — `resolve-inputs`, `preflight`, `fmt`, `checkov`, `bootstrap-tfstate`, `create-app-repo`, `create-app-issue`, `configure-environments`, `configure-federated-credentials`, `observe-ci`, `final-summary`; and the standalone `bootstrap-tfstate.yml` | `repo:<org>/<repo>:ref:refs/heads/main` |
| Environment `dev` | every job pinned to `environment: dev` — `plan`, `apply`, the `verify-infrastructure.yml` reusable workflow | `repo:<org>/<repo>:environment:dev` |
| Environment `staging` | same set of jobs, pinned to `environment: staging` | `repo:<org>/<repo>:environment:staging` |
| Environment `prod` | same set of jobs, pinned to `environment: prod` | `repo:<org>/<repo>:environment:prod` |

> **Check your repo's subject format first.** GitHub embeds immutable IDs in
> the subject claim of any repository created (or renamed/transferred) after
> July 15, 2026: the prefix becomes `repo:<org>@<owner-id>/<repo>@<repo-id>`
> instead of `repo:<org>/<repo>`, and Entra matches subjects verbatim. Query
> the exact prefix your platform repo presents and use it in the four
> subjects below:
>
> ```bash
> gh api "repos/$REPO/actions/oidc/customization/sub" --jq .sub_claim_prefix
> ```
>
> The snippets below assume the legacy prefix, which is what a platform repo
> created before that date presents. The *app* repos the platform creates
> need no such care from you — the `configure-federated-credentials` job
> queries each new repo's actual prefix before registering its credentials.

Create all four:

```bash
REPO="<your-org>/<repo-name>"   # e.g. deors/workshop-platform-eng

# 1. Branch-scoped credential (bootstrap jobs)
az ad app federated-credential create --id "$APP_ID" --parameters '{
  "name":     "github-main-branch",
  "issuer":   "https://token.actions.githubusercontent.com",
  "subject":  "repo:'"$REPO"':ref:refs/heads/main",
  "audiences": ["api://AzureADTokenExchange"]
}'

# 2-4. One credential per GitHub Environment
for ENV in dev staging prod; do
  az ad app federated-credential create --id "$APP_ID" --parameters '{
    "name":     "github-env-'"$ENV"'",
    "issuer":   "https://token.actions.githubusercontent.com",
    "subject":  "repo:'"$REPO"':environment:'"$ENV"'",
    "audiences": ["api://AzureADTokenExchange"]
  }'
done

# Verify
az ad app federated-credential list --id "$APP_ID" \
  --query "[].{name:name, subject:subject}" -o table
```

You should see exactly four rows.

---

## Step 3 — Assign Azure RBAC roles

The Service Principal needs two roles at **subscription scope**. The second
one — `Storage Blob Data Contributor` — is the easy-to-miss one: the bootstrap
script creates the state storage account with `allow-shared-key-access=false`,
so the only way the script can then create the container is via RBAC. The role
must be in place **before the first run**.

```bash
SCOPE="/subscriptions/$SUBSCRIPTION_ID"

# Manage control-plane resources (RGs, App Service, networking, …)
az role assignment create \
  --assignee-object-id      "$SP_OBJECT_ID" \
  --assignee-principal-type ServicePrincipal \
  --role  "Contributor" \
  --scope "$SCOPE"

# Read/write state blobs (Contributor does NOT cover the data plane).
# The condition document (checked into this repo) restricts the grant to
# blobs in containers named `tfstate` — every platform state container has
# that fixed name, so the SP can touch state files and no other blob data.
# Run this from a checkout of this repo.
az role assignment create \
  --assignee-object-id      "$SP_OBJECT_ID" \
  --assignee-principal-type ServicePrincipal \
  --role  "Storage Blob Data Contributor" \
  --scope "$SCOPE" \
  --condition "$(cat setup/azure-policies/sbdc-tfstate-containers-only.condition.txt)" \
  --condition-version "2.0"

# Verify
az role assignment list --assignee "$SP_OBJECT_ID" --scope "$SCOPE" \
  --query "[].roleDefinitionName" -o table
```

Expected output:

```
Result
-------------------------------
Contributor
Storage Blob Data Contributor
```

> **Why subscription scope?** During bootstrap the resource group and
> storage account don't exist yet, so any role on a narrower scope wouldn't
> apply. Once we evolve the platform to provision infrastructure for many
> apps in many subscriptions, this RBAC model will be revisited (likely a
> per-subscription identity rather than a single shared SP).

> **What the SP deliberately cannot do.** Neither role can create role
> assignments — `Contributor` excludes `Microsoft.Authorization/*/write` —
> so the identity GitHub Actions becomes can never grant itself (or anyone
> else) additional access, and the conditioned data-plane grant keeps it out
> of every blob that is not a Terraform state file. The default platform
> path never needs more: Key Vault access policies are control-plane writes
> `Contributor` covers, and the only role assignment the webapp template can
> create is gated on pulling from Azure Container Registry with managed
> identity (see below).

### Only if your apps pull from Azure Container Registry with managed identity

When the container registry URL ends in `.azurecr.io` and no registry
username is supplied, the webapp template grants the app's managed identity
`AcrPull` on your registry — a role assignment, which the two baseline roles
cannot create. Grant the SP delegation power constrained to exactly that one
role (the condition document is checked into this repo):

```bash
# From a checkout of this repo
az role assignment create \
  --assignee-object-id      "$SP_OBJECT_ID" \
  --assignee-principal-type ServicePrincipal \
  --role  "Role Based Access Control Administrator" \
  --scope "$SCOPE" \
  --condition "$(cat setup/azure-policies/rbac-admin-acrpull-only.condition.txt)" \
  --condition-version "2.0"
```

The condition limits the delegation to creating and deleting `AcrPull`
assignments only (`7f951dda-4ed3-4680-a7ca-43fe172d538d`) — the SP cannot
hand out Owner, Contributor, or anything else. With the default `ghcr.io`
registry this section does not apply; skip it.

On a run against an ACR, the platform behaves as follows:

- **No credential fallback.** For an `*.azurecr.io` registry, the registry
  secret IDs come from the run's inputs or `client_payload` only, never from
  the `PROVISION_AZURE_REGISTRY_*` repository variables. Those variables hold
  the private-registry credentials and would otherwise switch the pull to
  username + token. Passing the secret IDs explicitly still selects that
  path.
- **Registry resource group.** A pre-existing registry lives in its own
  resource group: pass it as `azure_registry_resource_group_name`. When it is
  empty, the template looks the registry up in the application's resource
  group, and the plan fails if it is not there.
- **Preflight.** A private ACR image cannot be checked anonymously. Preflight
  reports it as a warning — pulled with the platform identity, existence not
  verified — and the first deploy and its verify step confirm the pull.

> **Recorded decision — `Contributor` stays at subscription scope.** A
> custom role limited to the resource providers the template uses (the
> Azure twin of the AWS guide's scoped policy set) is deliberately
> deferred: resource groups are created dynamically so narrower scoping is
> impossible, every new template capability would mean maintaining the
> provider list, and with `User Access Administrator` gone `Contributor`
> cannot be escalated. Revisit if the platform outgrows the workshop.

### Allow the SP to manage its own federated credentials

After the platform provisions infrastructure for a new app, it must register
**three additional federated credentials** on this same App Registration —
one per environment, scoped to the new app repo (subjects
`repo:<owner>/<app>:environment:{dev,staging,prod}`, or the immutable-ID
variant `repo:<owner>@<id>/<app>@<id>:environment:{…}` that GitHub mints for
repos created after July 15, 2026 — the workflow queries the new repo for
whichever prefix it actually presents). Without these, deploy workflows in
the new repo fail at `azure/login` with `AADSTS700213`.

The platform workflow does this automatically (see job
`configure-federated-credentials`), but the SP needs **two** things to be
allowed to write to its own App Registration:

1. **Self-ownership** of the App Registration object (directory-level), and
2. The `Application.ReadWrite.OwnedBy` **application permission** on
   Microsoft Graph, with admin consent.

Ownership alone is sufficient for *user-delegated* flows but **not** for
*application-only* flows like the OIDC token a workflow runs under, even
in your own tenant — the corporate Entra default policy denies the call
with `Insufficient privileges to complete the operation`.

The infrastructure template also creates Entra objects during `apply`: two
app registrations per environment (the sign-in app `app-<app>-<env>` and its
end-to-end test client `app-<app>-<env>-e2e`, both owned by this SP) and the
role assignment that lets the test client call the API. That takes **two
more** Graph application permissions, granted the same way:

| Permission | Used for |
| --- | --- |
| `Application.ReadWrite.OwnedBy` | federated credentials on this SP; the app registrations the template creates (it owns them) |
| `AppRoleAssignment.ReadWrite.All` | assigning the test client to the `E2E.Access` role of the sign-in app |
| `Application.Read.All` | reading the service principals and roles involved in that assignment |

#### 1. Add the SP as owner of its own App Registration

```bash
APP_OBJECT_ID=$(az ad app show --id "$APP_ID" --query id -o tsv)

az ad app owner add \
  --id              "$APP_OBJECT_ID" \
  --owner-object-id "$SP_OBJECT_ID"

# Verify
az ad app owner list --id "$APP_OBJECT_ID" --query "[].id" -o tsv
```

#### 2. Grant the Microsoft Graph application permissions

This step **requires admin consent** in the tenant: a Global Administrator,
Privileged Role Administrator, Cloud Application Administrator, or
Application Administrator must run it (or grant consent in the portal). In a
corporate tenant this typically means filing an internal request.

```bash
# Microsoft Graph's well-known appId
GRAPH_APP_ID="00000003-0000-0000-c000-000000000000"
GRAPH_SP_ID=$(az ad sp show --id "$GRAPH_APP_ID" --query id -o tsv)

for PERMISSION in Application.ReadWrite.OwnedBy AppRoleAssignment.ReadWrite.All Application.Read.All; do
  # AppRoleId of the permission on Graph
  ROLE_ID=$(az ad sp show --id "$GRAPH_APP_ID" \
    --query "appRoles[?value=='${PERMISSION}'].id | [0]" -o tsv)

  # Grant it (admin consent required to execute this call)
  az rest --method POST \
    --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${SP_OBJECT_ID}/appRoleAssignments" \
    --headers "Content-Type=application/json" \
    --body "{
      \"principalId\": \"${SP_OBJECT_ID}\",
      \"resourceId\":  \"${GRAPH_SP_ID}\",
      \"appRoleId\":   \"${ROLE_ID}\"
    }"
done

# Verify — one row per permission granted above
az rest --method GET \
  --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${SP_OBJECT_ID}/appRoleAssignments" \
  --query "value[].{resource:resourceDisplayName, roleId:appRoleId}" -o table
```

#### Portal alternative

Entra ID → App registrations → your app → **API permissions** → **Add a
permission** → Microsoft Graph → **Application permissions** → tick
`Application.ReadWrite.OwnedBy`, `AppRoleAssignment.ReadWrite.All` and
`Application.Read.All` → **Add**. Then click
**Grant admin consent for &lt;tenant&gt;**.

> **Why `OwnedBy` and not `All`?** `Application.ReadWrite.OwnedBy` only lets
> the SP write to App Registrations where it is an owner (set in step 1
> above, and automatic for the ones the template creates).
> `Application.ReadWrite.All` would let it write to *any* App Registration
> in the tenant — a much wider blast radius. `AppRoleAssignment.ReadWrite.All`
> has no owner-scoped variant, which is why it is listed separately rather
> than folded into a broader grant.

### Bootstrap storage account — security model

The state storage account is created with:

- `--allow-shared-key-access false` — disables SAS/account keys; **AAD auth is
  the only way in**, gated by `Storage Blob Data Contributor`. This is the
  primary security boundary.
- `--allow-blob-public-access false` — no anonymous blob reads.
- `--https-only true` and `--min-tls-version TLS1_2`.
- Public network endpoint **enabled** (`defaultAction = Allow`). GitHub-hosted
  runners have no fixed egress IPs, so a firewall (`defaultAction = Deny`)
  would block the bootstrap and every `tofu init`. AAD-only auth
  + RBAC is what protects the account, not the network layer.

If your threat model requires network-level isolation, switch to a Private
Endpoint and run the workflows on a self-hosted runner inside the VNet. That
trade-off is intentionally out of scope for the workshop baseline.

> **Backend implication.** Because the SA forbids shared-key auth, the
> azurerm backend must also be told to use Azure AD against the blob endpoint
> (not just for credential acquisition). The workflow sets both
> `use_oidc=true` and `use_azuread_auth=true` (plus `ARM_USE_AZUREAD=true`).
> Without the second flag, `tofu init` hits `403 KeyBasedAuthenticationNotPermitted`
> even with a valid OIDC token.

### Web App network exposure — per-environment policy

Application Web Apps follow a deliberate per-env split:

| Env | Private Endpoint | Public endpoint | Rationale |
|-----|------------------|-----------------|-----------|
| `dev` | enabled | **enabled** | GitHub-hosted runners are not in the VNet and have no fixed egress IP. The dev environment intentionally accepts public traffic so the application repo's CI/CD can run an HTTP smoke test against `https://<webapp>.azurewebsites.net/health` after each deploy. |
| `staging` | enabled | **disabled** | PE-only. Mirrors the production posture so any data flowing through staging is treated with the same network sensitivity as prod. |
| `prod` | enabled | **disabled** | PE-only. The only path in is from the integration subnet via the private endpoint. |

The toggle is a module variable, `public_network_access_enabled` (default
`false`). Dev sets it to `true` explicitly; staging/prod inherit the secure
default. `CKV_AZURE_222` (Public network access disabled) is enforced for
prod and skipped for dev/staging in `.checkov.nonprod.yaml` so the dev
exception doesn't fail policy.

#### Deploy validation strategy

The application repository ships **two top-level workflows** that both
delegate to a reusable `deploy.yml`:

- **`ci.yml`** — runs on every push to `main` and on `workflow_dispatch`
  (the platform dispatches the first run itself, once the repository is
  configured; Actions stays disabled until then); builds, tests, and calls
  `deploy.yml` with `environment: dev`. The dev Web App has its public
  endpoint open, so the deploy step can finish with a real HTTP smoke test
  (`curl -fsS https://<webapp>.azurewebsites.net/health`).
- **`release.yml`** — promotes an **existing GHCR digest** to staging and
  then to prod, triggered by a Git release (`vX.Y.Z-RC` → staging,
  `vX.Y.Z` → prod). It does **not rebuild** the image:

  1. *Identify image* — `az webapp config show` against the source env
     (`dev` for RC, `staging` for GA) to read the currently-deployed
     `sha-<short>` tag.
  2. *Retag* — `docker pull <sha-tag>` then `docker tag` + `docker push`
     to add the release tag to the same digest in GHCR. The same image
     ends up with multiple tags: `sha-abc1234`, `1.4.0-RC`, `1.4.0`.
  3. *Deploy* — calls `deploy.yml` with the target environment
     (`staging` after `vX.Y.Z-RC`, `prod` after `vX.Y.Z`), pointing
     App Service at the new tag. The prod environment's reviewers
     approve before the prod step runs.

  Because staging and prod are PE-only, the deploy step uses
  **control-plane assertions only**:
  ```bash
  az webapp show        -g $RG -n $APP --query state          -o tsv  # should be 'Running'
  az webapp config show -g $RG -n $APP --query linuxFxVersion -o tsv  # contains the deployed image tag
  ```
  This proves the platform accepted the new image. App Service's built-in
  health check (configured in this module to hit `/health`) handles the
  "is it actually serving traffic?" question and marks unhealthy instances
  unavailable automatically — the platform's `verify` job assertions cover
  the rest.

  The retag-not-rebuild model means the exact bits that passed CI are the
  exact bits in prod — no chance of a release-time rebuild drift, and every
  released digest is traceable back to its `sha-<short>` and the commit.

Operators who need real HTTP smoke tests against PE-only environments
should run the deploy/release workflows on a self-hosted runner inside
`webapp_integration_subnet` (or a peered VNet). Out of scope for the
workshop baseline.

---

### Registry pull credentials (private registries)

Skip this when your images are public, or pulled from Azure Container
Registry with managed identity. When they live in a private username + token
registry — for example GHCR packages of private or internal repositories,
the template image used on first provision included, or a private Docker Hub
repository — App Service pulls them with a username and a token. Neither
passes through the platform: both are stored as Key Vault secrets in one
vault, and a run carries only the two secrets' **resource IDs**. The webapp
template grants the app's managed identity `Get` on that vault and sets the
registry username and password to Key Vault references that App Service
resolves at pull time. Writing that access policy is a control-plane change the SP's
`Contributor` role already covers.

**1. Create the registry vault once.** It must be in the **same subscription**
as the workloads, use the **access-policy** permission model (the template
rejects an RBAC vault at plan), and hold **registry credentials only** —
access policies are vault-wide, so every app granted on it can read every
secret in it:

```bash
az group create --name rg-platform-registry --location <region>
az keyvault create \
  --name                       <vault> \
  --resource-group             rg-platform-registry \
  --location                   <region> \
  --enable-rbac-authorization  false
```

The CLI gives the signed-in user full secret permissions on a new
access-policy vault. Anyone else who stores credentials in it needs
`az keyvault set-policy --name <vault> --upn <user> --secret-permissions get list set`.

**2. Store the username and the token.** For GHCR, a GitHub token with only
the `read:packages` scope whose owner can read the packages; GHCR accepts any
non-empty username with it, so the token owner's login is the natural value.
Read the token without echoing and pipe it in, so it never lands in the shell
history or the process list (`-o none` keeps the CLI from printing the stored
value back):

```bash
az keyvault secret set --vault-name <vault> --name <name>-username --value "<registry-user>" -o none
read -rs TOKEN
printf '%s' "$TOKEN" | az keyvault secret set --vault-name <vault> --name <name>-token --file /dev/stdin -o none
unset TOKEN
```

Rotation is a new version of the same secret: the references carry no
version, so App Service uses the latest one (restart the app to apply it at
once).

**3. Build the secrets' resource IDs.** The run needs ARM resource IDs, not
the `https://<vault>.vault.azure.net/secrets/<name>` URIs that
`az keyvault secret show` prints — the run rejects a URI:

```bash
VAULT_ID=$(az keyvault show --name <vault> --query id -o tsv)
echo "${VAULT_ID}/secrets/<name>-username"
echo "${VAULT_ID}/secrets/<name>-token"
# /subscriptions/<sub>/resourceGroups/rg-platform-registry/providers/Microsoft.KeyVault/vaults/<vault>/secrets/<name>-username
```

**4. Pass the pair.** Give `azure_registry_username_secret_id` and
`azure_registry_password_secret_id` on each run, or set them once as the
organization default (see *Lock in the target cloud* below). Set both or
neither, in the same vault: any other combination fails in *Resolve
inputs*. Like
`container_registry_url`, they take effect only when the app is created —
reconcile runs do not change the registry settings of an existing app.

### Custom hostname on your own domain (optional)

Skip this to serve every environment on its default
`app-<app>-<env>.azurewebsites.net` hostname. With `main_domain` set, each
environment is also served at `<app_name>.<environment>.<main_domain>` over
HTTPS, with a Let's Encrypt certificate kept in the environment's Key Vault.
Dev gets a public CNAME; staging and prod resolve the name only inside the
VNet, to the private endpoint. The run report and the app's tracking issue
then show that hostname as the application URL.

What has to exist beforehand:

1. **A public Azure DNS zone** named after the domain (e.g. `example.com`), in
   the platform subscription, in any resource group. Delegate it from your
   registrar by setting the domain's NS records to the zone's name servers
   (`az network dns zone show -g <rg> -n <domain> --query nameServers`). The
   certificate is issued with a DNS-01 challenge in this zone, so issuance
   fails until the delegation resolves publicly. [Configure DNS for Azure
   custom hostnames](configure-dns.md) walks through it with CLI commands,
   including delegating a subdomain from a Route 53 zone you already have.
2. **CAA records**, if the domain has any, must allow `letsencrypt.org`.

No new roles or Graph permissions are needed: the SP's subscription-scope
`Contributor` already covers writing records in the public zone and creating
the VNet-private zones.

Pass `main_domain` on every run for that application: provisioning and
reconcile, the delete workflows (they remove the app's records from the
public zone, which lives outside the environment's resource group), and the
drift sweep (`DRIFT_AZURE_MAIN_DOMAIN` for scheduled runs, see step 5). Pass
`dns_zone_resource_group_name` too only when several zones in the
subscription share that name; otherwise the zone is looked up by name.

The certificate is renewed by re-applying: any provisioning or reconcile run
in the last third of the certificate's lifetime renews it without downtime.
Nothing renews without a run, and nothing schedules one: re-run the
provisioning workflow for each environment more often than a third of the
certificate's lifetime (every 30 days for today's 90-day certificates). The
scheduled drift sweep does **not** report a due renewal. It runs a
refresh-only plan, which compares the state with what exists in Azure, while
a renewal only shows up in a full plan against the configuration. It also
ignores the renewal hints the certificate authority returns on every read,
so they don't open a drift issue each week. The signal
that a renewal is overdue is `verify`, which fails when the bound
certificate has 14 days or less left.

## Step 4 — Trigger the first run

In the GitHub UI: **Actions → Azure - Provision & Reconcile Application
Resources → Run workflow**, and provide:

| Input | Required | Value for the first test |
| ----- | -------- | ------------------------ |
| `app_name` | yes | `test-webapp` (3–22 chars, lowercase, digits, hyphens) |
| `environment` | yes | `dev` — promotion order is enforced: `staging` can only be requested once `dev` is provisioned, `prod` once `dev` and `staging` both are ready (requesting `all`, or reconciling an environment that already exists, always passes) |
| `azure_tenant_id` | no* | the tenant GUID captured in step 1 — falls back to the `PROVISION_AZURE_TENANT_ID` repository variable |
| `azure_subscription_id` | no* | the GUID captured in step 1 — falls back to `PROVISION_AZURE_SUBSCRIPTION_ID` |
| `azure_client_id` | no* | the `appId` captured in step 1 — falls back to `PROVISION_AZURE_CLIENT_ID` |
| `azure_region` | no* | `westeurope` — Azure region for the tfstate storage account and every provisioned resource; falls back to `PROVISION_AZURE_REGION`. There is deliberately no built-in default: an implicit region silently deploys to the wrong place |
| `main_domain` | no | _(leave empty — default hostname only)_ root domain of a public Azure DNS zone, from *Custom hostname on your own domain* above; each environment is also served at `<app>.<env>.<domain>` |
| `dns_zone_resource_group_name` | no | _(leave empty — the zone is looked up by name)_ resource group of that zone, when its name is ambiguous in the subscription |
| `infra_template_repo` | yes | the `<owner>/<name>` of the infrastructure template repo |
| `infra_template_ref` | no | _(leave empty — uses the template's default branch)_ git ref (tag, branch, or commit SHA) to pin the infra template |
| `app_template_repo` | no | the `<owner>/<name>` of the application template repo; **leave empty to skip the app-repo phase** (infra-only run) |
| `app_template_ref` | no | _(leave empty — uses the template's default branch)_ git ref (tag, branch, or commit SHA) to pin the app template |
| `container_image` | yes | image reference **without** the registry host, e.g. `deors/template-helloworld-express:sha-af53b68`. The archetype fixes the container contract — port 8080, health endpoint `/health`; the image must follow it |
| `container_registry_url` | no | _(leave empty — defaults to `ghcr.io`)_ registry host for the image |
| `azure_registry_username_secret_id` | no* | resource ID of the Key Vault secret holding the registry username, from *Registry pull credentials* above, paired with `azure_registry_password_secret_id` in the same vault — empty for public images or ACR; falls back to `PROVISION_AZURE_REGISTRY_USERNAME_SECRET_ID`, except for an `*.azurecr.io` registry |
| `azure_registry_password_secret_id` | no* | resource ID of the Key Vault secret holding the registry token — empty for public images or ACR; falls back to `PROVISION_AZURE_REGISTRY_PASSWORD_SECRET_ID`, except for an `*.azurecr.io` registry |
| `azure_registry_resource_group_name` | no | _(leave empty — the application's resource group)_ resource group of the `*.azurecr.io` registry pulled with managed identity, from *Only if your apps pull from Azure Container Registry with managed identity* above |
| `ci_workflow_file` | no | _(leave empty — defaults to `ci.yml`; only used when `app_template_repo` is set)_ the workflow must accept `workflow_dispatch` |

> **Reconcile caveat.** `container_image` only matters on the first apply —
> afterwards CI/CD workflows own the deployed container image. The registry
> inputs likewise apply only when the app is created.

\* **no\*** = optional *per run*, but a value must come from somewhere: the
input always overrides the repository variable, and when neither is present
the run fails fast naming both ways to supply it. See *Lock in the target
cloud* below. The two registry inputs are the exception: with neither set the
run pulls without credentials, or with the managed identity for an ACR.

### Lock in the target cloud (recommended)

In most organizations the target cloud is locked in, so passing the same
identity parameters on every request is boilerplate. Set them once as
repository variables and every form/CLI/API request can omit them:

```bash
gh variable set PROVISION_AZURE_TENANT_ID       -R <org>/<platform-repo> --body "<tenant-guid>"
gh variable set PROVISION_AZURE_SUBSCRIPTION_ID -R <org>/<platform-repo> --body "<subscription-guid>"
gh variable set PROVISION_AZURE_CLIENT_ID       -R <org>/<platform-repo> --body "<client-guid>"
gh variable set PROVISION_AZURE_REGION          -R <org>/<platform-repo> --body "westeurope"
```

When the organization's images are private, also set the registry pair —
the two secret resource IDs from *Registry pull credentials* above (both, or
neither):

```bash
gh variable set PROVISION_AZURE_REGISTRY_USERNAME_SECRET_ID -R <org>/<platform-repo> --body "/subscriptions/<sub>/resourceGroups/rg-platform-registry/providers/Microsoft.KeyVault/vaults/<vault>/secrets/<name>-username"
gh variable set PROVISION_AZURE_REGISTRY_PASSWORD_SECRET_ID -R <org>/<platform-repo> --body "/subscriptions/<sub>/resourceGroups/rg-platform-registry/providers/Microsoft.KeyVault/vaults/<vault>/secrets/<name>-token"
```

A per-run input always overrides the variable (the provisioning form hides
these fields behind an "override the organization's defaults" checkbox).

The same variables back **every workflow that touches cloud resources**: the
provisioning/reconciling workflow, the delete workflows (single environment
and all-environments), the verification workflow, and the tagging workflow
all fall back to them when dispatched without explicit cloud parameters.
Workflow-to-workflow calls are unaffected — reusable-workflow inputs stay
required, and callers always pass explicit values.

### What you should observe

Each row below names the job exactly as it appears in the run's UI. Jobs
marked _(app phase)_ only appear when `app_template_repo` is provided.

```
Resolve inputs                    ✓ validated inputs, derived sttf<app><sub>, pull mode (platform identity, registry credentials or anonymous) in the summary
Preflight checks                  ✓ template repos + pinned refs exist, container image pullable anonymously (a missing image or tag fails; with registry credentials or an ACR pulled with managed identity, a private image is reported as not verifiable), NVD API key set (app phase), environment promotion order respected
Checkov · {env}                   ✓ no findings
OpenTofu fmt check                ✓ formatting clean
Bootstrap tfstate storage         ✓ rg-test-webapp-tfstate + storage account + container
Plan · {env}                      ✓ tofu plan generated, artifact uploaded
Apply · {env}                     ✓ tofu apply succeeded, authentication details in the job summary
Verify · {env}                    ✓ control-plane assertions passed
Create application repo           ✓ <owner>/<app_name> created from template   (app phase)
Create app repo issue             ✓ per-run tracking issue opened               (app phase)
Configure env · {env}             ✓ GitHub Environment + variables set          (app phase)
Federated credential · {env}      ✓ AAD subject registered on the SP            (app phase)
Observe CI in app repo            ✓ CI watched, build+test+dev-deploy succeeded (app phase, first run only)
Comment on app issue              ✓ run outcome posted to the app issue         (app phase, also on failure)
Comment on infra issue            ✓ run outcome (plan, apply, verify) posted to the infra issue, also on failure
Run report                        ✓ run result + per-stage outcome, links to the issues, per-environment access details (URL, test identity, credential commands)
```

The exact storage account name shows up in the `bootstrap-tfstate` job logs as
`TFSTATE_STORAGE_ACCOUNT=...`. The plan output (and the binary `tfplan` file)
is attached as a workflow artifact named `tfplan-test-webapp-dev`, retained
for 7 days. The plan is then consumed by the `apply` job, which provisions
the resources for real, after which `verify` runs control-plane assertions
against the live infrastructure.

Every environment enforces Microsoft Entra ID sign-in. The **Run report**
job (and the comment on the app repository's tracking issue) ends with an
**Access** block per environment: the application URL, the two app
registrations and their client IDs, the environment's Key Vault
(`kv-<app>-<env>`) with the names of the five secrets it holds, the exact
`az keyvault set-policy` and `az keyvault secret show` commands that let you
read the end-to-end test credentials, and how people get access — a
directory administrator assigns them under Enterprise applications →
`app-<app>-<env>` → Users and groups (unassigned users get `AADSTS50105`;
Global Administrators are exempt). Runs with registry credentials add the
resource IDs of the Key Vault secrets holding the registry username and token.
Secret values never appear in logs or summaries.

When `app_template_repo` is provided, the run also creates the application
repository from your template, configures its GitHub Environments + variables
(`AZURE_REGION`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`,
`AZURE_CLIENT_ID`, `AZURE_RESOURCE_GROUP`, `AZURE_WEBAPP_NAME`, and
`DEPLOY_TARGET_CLOUD=azure` — the
environment-scoped switch the app repo's deploy router reads to pick its
cloud, so different environments of one app can target different clouds),
registers the per-env federated credentials on the platform SP, starts and
observes the first CI run in the new repo, and posts a summary comment on the per-run
tracking issue. When `app_template_repo` is omitted, all of those steps are
skipped and only the infra issue and final summary are written.

Every tracking issue a run opens receives an outcome comment, whatever the
run's result. On a run that did not succeed it names the first stage that
did not succeed, lists every stage's result and asks the application team
to contact the platform team with the run link; on success it asks them to
verify on their side. The two issues of a run link to each other. The
platform never closes them: the application team does.

---

## Step 5 — Configure scheduled drift detection (optional)

The `detect-drift.yml` workflow compares the recorded Terraform state against
the live Azure resources (`tofu plan -refresh-only`) and opens an issue in
the affected application's **infrastructure repo** (`<app>-infra`) when it finds
drift or an error. The provision workflow refreshes the state right after
`apply`, so values the provider only reads back after creation are recorded
and a sweep on a freshly provisioned environment reports only genuine
changes — including settings the application's own deploy pipeline updates. It has three entry points: a weekly `schedule` (Mondays at
05:23 UTC — an off-peak minute, since GitHub delays top-of-the-hour schedules
the most), manual `workflow_dispatch`, and `workflow_call` (so other workflows
can reuse it).

To change the cadence, edit the `cron` expression in `detect-drift.yml`. It
cannot be moved to a repository variable — GitHub does not evaluate `${{ }}`
expressions in the `on:` block, so a templated cron never fires. Scheduled runs
are also best-effort: GitHub delays them under load and disables them after 60
days of repository inactivity.

For each environment the workflow classifies the result from the
(managed-state × resource-group) matrix:

| Terraform state | Resource group | Result |
|-----------------|----------------|--------|
| empty / missing | absent | ⏭️ **skipped** — never provisioned |
| empty / missing | present | 🔴 **drift** — unmanaged/orphaned resource group |
| has resources | absent | 🔴 **drift** — all managed resources missing |
| has resources | present | refresh-only plan → ✅ no drift, 🔴 drift, or ⚠️ error |

When drift is found the run stays **green** and reports via an issue; the run
only goes **red** when the check itself errors (init/plan failure, missing
directory, unreadable state), so a real problem with the sweep is visible and
any `workflow_call` caller can react. The issue body carries the per-environment
status, a follow-up comment carries the structured breakdown
(added / removed / replaced / modified / tag-only), and the raw `terraform`
plan output, binary plan and plan JSON are uploaded to the run as the
`drift-<app>` artifact.

Manual and called runs pass their parameters as inputs. The **scheduled run
cannot** — GitHub `schedule` events carry no inputs — so it reads them from
**repository variables**, all `DRIFT_`-prefixed to make clear they exist solely
to drive the automated sweep:

| Repository variable | Required | Description |
|---------------------|----------|-------------|
| `DRIFT_AZURE_APP_NAMES` | yes | Application name(s) to check, comma-separated (e.g. `myapp,otherapp`). The workflow fans out one matrix job per app. |
| `DRIFT_AZURE_ENVIRONMENTS` | no | Environment(s) to check: `all` (default) or a comma-separated subset of `dev`/`staging`/`prod`. |
| `DRIFT_AZURE_TENANT_ID` | yes | Azure Tenant ID used for the OIDC login. |
| `DRIFT_AZURE_SUBSCRIPTION_ID` | yes | Azure Subscription ID hosting the apps' resources and tfstate. |
| `DRIFT_AZURE_CLIENT_ID` | yes | Client ID of the platform App Registration. |
| `DRIFT_AZURE_REGION` | yes | Azure region of the resources under check (e.g. `westeurope`). Required by the infra template; a refresh-only plan will not run without it. |
| `DRIFT_AZURE_MAIN_DOMAIN` | no | Root domain the apps were provisioned with, when they use a custom hostname. The template creates its custom hostname resources only when `main_domain` is set, so the sweep must use the provisioning value. One value applies to every app in the sweep. |

Set them under **Settings → Secrets and variables → Actions → Variables**, or
via the CLI:

```bash
gh variable set DRIFT_AZURE_APP_NAMES       -R <org>/<platform-repo> --body "test-webapp"
gh variable set DRIFT_AZURE_ENVIRONMENTS    -R <org>/<platform-repo> --body "all"
gh variable set DRIFT_AZURE_TENANT_ID       -R <org>/<platform-repo> --body "<tenant-guid>"
gh variable set DRIFT_AZURE_SUBSCRIPTION_ID -R <org>/<platform-repo> --body "<subscription-guid>"
gh variable set DRIFT_AZURE_CLIENT_ID       -R <org>/<platform-repo> --body "<client-guid>"
gh variable set DRIFT_AZURE_REGION          -R <org>/<platform-repo> --body "westeurope"
# Only for apps provisioned with main_domain
gh variable set DRIFT_AZURE_MAIN_DOMAIN     -R <org>/<platform-repo> --body "example.com"
```

The drift job authenticates with the **branch-scoped** federated credential
(`repo:<org>/<repo>:ref:refs/heads/main`) already configured in step 2 — it is
read-only and never binds a GitHub Environment, so no extra OIDC subject is
needed. Issue creation in the `<app>-infra` repo uses the same `GH_PAT` secret
configured in the
[GitHub setup guide](setup-github.md).

The `DRIFT_AZURE_*` variables are the opt-in for the scheduled sweep — the
schedule itself ships with the workflow file. If **none** of them are set,
a scheduled run skips cleanly with a notice in its summary. If only **some**
are set (or any other required input is missing), the run fails fast with a
clear error: partial configuration is a mistake, and silence would hide it.

---

## Tearing down an application

`delete-app-resources-single.yml` tears down one environment and `delete-app-resources-all.yml` tears down
every environment, then the state backend. Each environment's teardown runs
`tofu destroy` with the application's infrastructure repository, then
removes the GitHub Environment and the OIDC access, and ends with a sweep
report of anything left. The resource group `rg-<app>-<env>` is deleted after the destroy, which
removes whatever the destroy left inside it.

Delete the application's repositories only after the teardown has finished.
Without the infrastructure repository the destroy is skipped. See
[Troubleshooting](troubleshooting.md#both-clouds--teardown-destroy-skipped-infra-repo-not-found-n-resources-in-state)
for what happens then, and for
[how to read the sweep report](troubleshooting.md#both-clouds--reading-the-teardown-sweep-report).

---

## Troubleshooting

Azure identity/login failures (`AADSTS70021`, `Insufficient privileges`) and
Terraform state problems (`AuthorizationFailed`, `Failed to query container`,
`Error refreshing state`) are collected in [Troubleshooting](troubleshooting.md):

- [Cloud integration and login](troubleshooting.md#cloud-integration-and-login)
- [Terraform state](troubleshooting.md#terraform-state)

For the Azure resources themselves — App Service, networking, the template's
Checkov baselines — see the
[infrastructure template's troubleshooting](https://github.com/deors/template-terraform-azure-webapp#troubleshooting).
---

## What's next

With the first run green end-to-end, the typical follow-up workshop topics are:

- **Iterate on the application** — push to the new repo's `main`; the
  template's **CI workflow** builds, tests, and (on success) deploys to dev.
- **Promote to staging / prod** — the template ships a **release workflow**
  that promotes a built image to staging and then to prod, using the same
  per-env GitHub Environments + variables this platform configured (so
  `prod` honours whatever protection rules / reviewers you've added on its
  environment). Trigger it by creating a GitHub Release in the app repo —
  `vX.Y.Z-RC` deploys to staging, `vX.Y.Z` deploys to prod — or run it
  manually from *Actions → Release → Run workflow* for ad-hoc promotions.
  The release workflow performs control-plane validation only against
  staging/prod — HTTP smoke tests don't work from a GitHub-hosted runner
  against PE-only envs (see *Web App network exposure* in step 3).
- **Try the self-service web UI** — enable GitHub Pages on this repo
  (`Settings → Pages → Source: Deploy from a branch / main / /docs`), then
  fire subsequent runs from `https://<owner>.github.io/<repo>/`. The page
  works for *provision* (new env on an existing app) and *reconcile* runs
  too, not just first-time bootstrap.
- **Pick the next item from the roadmap** — destroy/decommission, scheduled
  drift detection, container console logs in the module, and cost reporting
  are the most-requested next steps.
