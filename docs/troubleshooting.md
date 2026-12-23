---
title: Troubleshooting
description: Self-service provisioning & reconciling application resources, multi-cloud, driven by GitHub Actions + Terraform.
---

[← back to home](index.md)

Where a problem is documented follows who owns it:

| Area | Owner | Covered in |
|------|-------|-----------|
| GitHub, Actions, workflows, the provisioning forms | this repository | [below](#github-actions-and-the-provisioning-forms) |
| Terraform remote state | this repository | [below](#terraform-state) |
| Integration and login with a cloud provider | this repository | [below](#cloud-integration-and-login) |
| A cloud's own services and how a template configures them | the infrastructure template | [Azure](https://github.com/deors/template-terraform-azure-webapp#troubleshooting) · [AWS](https://github.com/deors/template-terraform-aws-fargate#troubleshooting) |

The split is deliberate. The platform provisions *any* archetype, so anything
tied to the resources a specific template creates — health checks, DNS,
certificates, per-cloud Checkov baselines — belongs beside that Terraform, not
here. Everything the platform itself owns lives on this page, once, covering
every cloud rather than being restated in each cloud's setup guide.

---

## GitHub, Actions and the provisioning forms

### `HTTP 403: Resource not accessible by personal access token`

Returned by a provisioning form, `scripts/trigger-provision-<cloud>.sh`, or a
raw `POST /repos/<owner>/<repo>/dispatches`.

The token needs **Contents: read and write** (fine-grained PAT or GitHub App
installation token) or the classic `repo` scope. *Actions: write* sounds like
the right permission for triggering a workflow but is **not** accepted for
`repository_dispatch` — this is the most common cause of the 403.

That is the only scope needed. The token does **not** require any cloud or
template-repo permissions; once dispatched, the workflow uses the platform's
`GH_PAT` for cross-repo work and OIDC for the cloud. See
[Token requirements](pages.md#token-requirements).

### CI in the new app repo fails with `denied: permission_denied: write_package`

The container push to GHCR (`docker push ghcr.io/<owner>/<repo>:<tag>`) is
rejected. The new repository keeps GitHub's read-only default for the
workflow token, and that is not the cause: a job's `permissions:` block
grants what it lists whatever the default. Common causes, in rough order of
frequency:

1. **A pre-existing GHCR package linked to a different repo (or unlinked).**
   If a package with the same name already exists in the owner's namespace
   from a deleted repo or earlier experiment, GHCR refuses pushes from this
   repo even with correct permissions. Re-using an application name hits
   this. Visit `https://github.com/orgs/<owner>/packages` (or
   `/users/<owner>/packages`), open the package's settings and either
   **delete** it or use **Manage Actions access** to give the new repository
   write access.

2. **The pushing job does not declare `packages: write`.** A `permissions:`
   block replaces the default instead of merging with it, and a job without
   one gets the read-only default. The workflow or job that pushes must list
   every scope it needs, e.g. `contents: read`, `packages: write`,
   `id-token: write`.

3. **The login step uses the wrong token or username.** For `docker
   login ghcr.io`, expect `username: ${{ github.actor }}` and
   `password: ${{ secrets.GITHUB_TOKEN }}` — typos or a stale PAT will fail
   with the same `denied` error.

4. **Image namespace mismatch.** GHCR only accepts pushes to
   `ghcr.io/<owner>/<name>` where `<owner>` matches the repo owner. A tag
   computed against a different org/user is rejected.

Useful diagnostic command:

```bash
gh run view <run-id> -R <owner>/<app> --log-failed
```

### First CI run fails at `Set up job`: `The actions … are not allowed in <owner>/<app>`

The full message ends with `because all actions must be from a repository
owned by <owner>` (or names the allowed patterns), yet the repository's
Actions settings allow those actions. The platform creates a new application
repository with Actions disabled and enables it just before dispatching the
first CI run; for a short time afterwards GitHub can still check new runs
against a stricter policy than the one the settings show.

The platform waits before dispatching and, when the first CI run is rejected
this way anyway, reruns it once: the *Observe CI in app repo* job logs a
warning and the Run report and the app issue comment say the run was rerun.
If the rerun is rejected too, the policy really is restrictive: check
**Settings → Actions → General** in the app repository and, for an
organization, the organization's Actions policy, then rerun the CI run:

```bash
gh api repos/<owner>/<app>/actions/permissions
gh run rerun <run-id> -R <owner>/<app>
```

### Preflight — the container image check fails or warns

Preflight checks the image anonymously against its registry: the platform
holds no registry credentials and never uses its own GitHub token for this.
The detail line quotes the registry's answer.

- **`not found — the registry has no such repository, tag or digest`**: the
  reference does not exist, with or without registry credentials on the run.
  On GHCR this also covers a repository that is not visible anonymously: GHCR
  denies the anonymous token (403) for a missing repository, but answers 401
  for a private package. Fix the image name or tag.
- **`not pullable anonymously and the run has no registry credentials`**: the
  image is private (or, on registries that answer both cases alike, does not
  exist). Pass the run's registry credentials, or fix the image reference.
- **Warning `requires authentication, so preflight could not verify that it
  exists`**: the image is private and the run has registry credentials. On
  registries that answer a private and a missing image alike (Docker Hub, for
  example), a mistyped reference also lands here. The
  run continues; the first deploy pulls with those credentials and its verify
  step confirms the pull. If the app then fails to pull, see the
  unauthorized-pull entries under *Cloud integration and login*.
- **Warning `pulled with the platform identity; preflight could not verify it
  exists`**: the image is in the cloud's own registry (an `*.azurecr.io` ACR
  on Azure, an ECR registry on AWS) and the run has no registry credentials,
  so the platform identity pulls it. ACR and ECR answer a private and a
  missing image alike, so a mistyped reference also lands here. The first
  deploy and its verify step confirm the pull. On Azure, a plan failure on
  the registry lookup means `azure_registry_resource_group_name` does not
  name the registry's resource group.
- **`could not check … registry unreachable`**: the registry host is wrong or
  was not reachable from the runner. Check `container_registry_url`.

### Checkov reports new findings after a Terraform change

The `checkov` job gates every provisioning run and is scanned per environment:
`prod` against the template's `.checkov.yaml`, `dev`/`staging` against its
`.checkov.nonprod.yaml`. A finding that appears only on `prod` is usually
intentional — the non-prod config skips a handful of prod-only baselines.

Either fix the finding or, if you've judged it a false positive or
not-applicable, add a justified entry to the template's Checkov config
documenting why the check is skipped. See
[`CONTRIBUTING.md`](CONTRIBUTING.md#terraform) for the rules around skips, and
the template's own troubleshooting for which checks it already skips and why.

Findings are uploaded to the repository's *Security* tab under the category
`checkov-terraform-<app_name>-<env>`, the same scheme on every cloud. Each
application and environment keeps its own current analysis, so provisioning
one application never closes another application's alerts. Filter the alerts
list by that category to see one application's findings.

### A scheduled drift run does nothing, or reports less drift than expected

`schedule` events cannot carry inputs, so scheduled runs read their parameters
from repository variables (`DRIFT_AZURE_*`, `DRIFT_AWS_*`). A missing required
variable fails the run fast with an explicit error rather than silently doing
nothing.

Note that the cron expression itself **cannot** be driven by a variable:
GitHub does not evaluate `${{ }}` anywhere in the `on:` block, so a templated
schedule is parsed as a literal, malformed cron and never fires. It has to be
a hard-coded string in the workflow file.

Under-reporting is a different failure. Where a template gates resources on an
input being non-empty — AWS's `main_domain`, which guards the ACM certificate
and Route 53 record — passing an empty value makes the refresh-only plan skip
those resources entirely and report *less* drift than exists. Those inputs are
therefore mandatory even though the underlying Terraform variable has a
default. A wrong value fails loudly, which is the intended trade.

On Azure `main_domain` stays optional, because a custom hostname is optional
there. When the apps under sweep were provisioned with one, set
`DRIFT_AZURE_MAIN_DOMAIN` (or the `main_domain` input) to the same value, or
their custom hostname resources go unchecked.

A due certificate renewal of the Azure custom hostname is not drift and never
appears in the sweep: the refresh-only plan compares the state with Azure, and
the renewal is a change of configuration that only a full plan shows. A
provisioning or reconcile run renews it; `verify` fails once 14 days or less
are left.

The certificate's renewal hints (`renewal_info_*` on `acme_certificate`) are
read from the certificate authority on every refresh and change between
reads. The sweep ignores a change limited to them and reports the environment
as no drift, noting that the hints were ignored; any other change to the
certificate is still reported.

The container image belongs to the application's deploy pipeline once the
first CI run has deployed it: the template's image only exists so the service
can be created and its health checked. Every deploy changes it, and the
templates' `ignore_changes` has no effect on a refresh-only plan, so both
sweeps ignore a change limited to the deployed image:

- Azure: `app_settings.IMAGE_TAG`, `site_config[0].application_stack[0].docker_image_name`
  and `site_config[0].linux_fx_version` on the web app and its staging slot.
- AWS: `task_definition` on the ECS service, and the target group in its
  `load_balancer` block when a blue/green release switches it between the
  environment's own blue and green target groups.

An environment with only such a change is reported as no drift. Any other
change to the same resource is still reported, together with the image
attributes; the plan JSON in the run's artifact keeps the full diff.

### Environments exist but OIDC still fails

Check the environment **name** matches exactly — the OIDC subject is
`repo:<org>/<repo>:environment:<env>`, and `Dev` will not match `dev`.
See [Cloud integration and login](#cloud-integration-and-login) for the rest
of the trust configuration.

---

## Terraform state

The platform owns the state backend for every cloud: one bucket or storage
account per application, bootstrapped by
`scripts/bootstrap-tfstate-<cloud>.sh` and safe to re-run. Symptoms below are
grouped by cloud only where the error text differs.

### `tofu init` cannot find the backend

**AWS — `NoSuchBucket`.** The bucket is named
`tf-state-<app20>-<account8>`, where `<app20>` is the app name lowercased with
`_` stripped and truncated to 20 characters, and `<account8>` is the first 8
characters of the AWS account ID. The formula is duplicated in three places
that must agree: `scripts/bootstrap-tfstate-aws.sh`, `detect-drift-aws.yml`
(which resolves the account via STS after login) and
`provision-infrastructure-aws.yml` (which derives it from field 5 of the role
ARN, with no STS call). If init can't find the bucket, either the bootstrap
job didn't run, or it ran against a different account than plan/apply did —
that is, the role ARN and the credentials in play disagree.

**Azure — `Error refreshing state`.** Most often a missing
`Storage Blob Data Contributor` assignment on the service principal; see the
next entry. If RBAC is correct, confirm the workflow passes `use_oidc=true`
and `use_azuread_auth=true` in its `-backend-config` flags (it does, by
default).

### `AuthorizationFailed` during `bootstrap-tfstate` (Azure)

The service principal lacks one of the three required RBAC roles, or
propagation hasn't finished. Re-run after a minute. If it persists, re-run the
`az role assignment list` command from *step 3* of the
[Azure setup guide](setup-azure.md) and confirm all three roles are listed at
subscription scope.

### `Failed to query container 'tfstate' on '<account>'` (Azure)

`scripts/bootstrap-tfstate-azure.sh` traps this on the
`az storage container exists` call. Two possible causes:

1. **RBAC**: the SP has `Contributor` (control plane) but not
   `Storage Blob Data Contributor` (data plane). Re-check step 3 of the Azure
   setup guide.
2. **Network rules**: the storage account has `defaultAction = Deny` (created
   by an earlier version of the script, or modified manually). The
   GitHub-hosted runner has no fixed egress IP and is blocked. Fix:

   ```bash
   az storage account update \
     --name <account> --resource-group <rg> --default-action Allow
   ```

   The current bootstrap script keeps `defaultAction = Allow` by design — see
   the security-model note in step 3.

### `No blob data access on '<account>' after 300s` (Azure)

The bootstrap ends by listing blobs as the caller, because creating the
container only needs a control-plane permission that Owner and Contributor
already hold, while the state backend needs `Storage Blob Data Contributor`.
A role assignment the script has just created usually takes effect within a
couple of minutes, and the script waits for it. A timeout means one of these:

- The assignment is still propagating. Re-run the script; it is idempotent.
- The caller holds no data role on the account. This happens with a local run
  without `--principal-id`, or with a `--principal-id` that names someone else.
  Pass your own object ID (`az ad signed-in-user show --query id -o tsv`).

`BOOTSTRAP_READY_TIMEOUT` (seconds) changes the wait. The AWS script ends with
the same kind of probe, listing the state bucket.

---

## Cloud integration and login

Every cloud uses the same mechanism: GitHub issues a short-lived OIDC token,
the cloud accepts it if the token's **subject** matches something it trusts.
Almost every failure here is a subject that doesn't match, so start by
comparing the exact subject string on both sides.

Three subject shapes are in play. Confusing them explains most "it works for
some jobs but not others" reports:

| Who is authenticating | Subject |
|---|---|
| Platform jobs with no GitHub Environment binding (`resolve-inputs`, `bootstrap-tfstate`, trust registration) | `repo:<owner>/<platform-repo>:ref:refs/heads/main` |
| Platform jobs bound to an environment (`plan`, `apply`, `verify`) | `repo:<owner>/<platform-repo>:environment:<env>` |
| The application repo's own deploy workflow | `repo:<owner>/<app>:environment:<env>` |

The first two are part of the one-time cloud setup. Only the third is
registered automatically, by the provisioning workflow, and only when an
application template repo was supplied — an infra-only run never registers
app-repo subjects.

### Both clouds — the subject has `@<numbers>` in it (repos created after July 15, 2026)

On top of the three shapes there are two subject **formats**. Repositories
created (or renamed/transferred) after July 15, 2026 present immutable-ID
subjects — `repo:<owner>@<owner-id>/<repo>@<repo-id>:…` instead of
`repo:<owner>/<repo>:…` — and both Entra and IAM match subjects verbatim, so
a credential registered in one format never matches a token minted in the
other. The tell is the assertion subject quoted in the error containing
`@<numbers>`, e.g.:

> AADSTS700213: No matching federated identity record found for presented
> assertion subject 'repo:deors@4376867/test-webapp@1349999312:environment:dev'.

The provisioning workflows handle this themselves: they ask GitHub which
prefix the new app repo actually presents
(`gh api repos/<owner>/<repo>/actions/oidc/customization/sub`) before
registering its subjects, and the decommission workflows remove either
format. Where it can still bite you is the **platform repo's own** manually
registered subjects: if you stand up a fresh platform repo after the cutover,
query its prefix with the same API call and register the four setup-guide
subjects with that prefix.

### Azure — `AADSTS70021` / `AADSTS700213`: `No matching federated identity record found`

The token's subject doesn't match any federated credential on the App
Registration. Re-check:

- The repo slug is exactly `<org>/<repo>` — case-sensitive.
- The subject **format** matches: if the quoted assertion subject contains
  `@<numbers>`, see the previous section — the repo presents immutable-ID
  subjects and the credential was registered in the legacy format.
- For environment subjects, the GitHub Environment exists with the exact
  name (`dev`, `staging`, `prod`) and the job runs against it.
- If you triggered the workflow from a branch other than `main`, the
  branch-scoped credential won't match. Either trigger from `main` or add
  another federated credential for that branch.

### Azure — federated credential already exists with a stale subject

The `Federated credential · <env>` job fails reporting that the credential
named `<owner>-<app>-<env>` already exists but holds a different subject than
the app repo now presents. App names are not reused, so this almost always
means the app repo was **deleted and recreated** (e.g. while troubleshooting
an initial provisioning): GitHub embeds an immutable repo ID in OIDC
subjects, so the recreated repo presents a new subject and the stale
registration can never match a token again.

The workflow deliberately never repoints or deletes an existing identity
credential — that is an operator's decision. The job summary shows both
subjects side by side. Typically the fix is to remove the stale registration
and re-run:

```bash
az ad app federated-credential delete --id <azure_client_id> --federated-credential-id <owner>-<app>-<env>
```

### Azure — `Insufficient privileges to complete the operation` registering a federated credential

The `configure-federated-credentials` job calls
`az ad app federated-credential create`, which hits Microsoft Graph
(`POST /applications/{id}/federatedIdentityCredentials`). Two things are
required and people commonly stop after the first:

1. The SP is an **owner** of its own App Registration
   (`az ad app owner add …`).
2. The SP has the `Application.ReadWrite.OwnedBy` Graph application
   permission **with admin consent**.

Without (2), even a fully-owning SP gets `Insufficient privileges`. Run the
two-step procedure in *step 3 — Allow the SP to manage its own federated
credentials* of the [Azure setup guide](setup-azure.md). Step (2) requires a
directory-role admin (Global, Privileged Role, Cloud Application, or
Application Administrator) — in a corporate tenant this is usually an internal
request.

### Azure — `Error due to concurrent requests being made to the tenant` on a federated credential

Every provision and teardown adds or removes federated credentials on the same
platform App Registration, and Entra ID refuses concurrent writes to one
application with this error. The `Federated credential · <env>` job and the
teardown's `Remove OIDC federated credential` step retry it up to five times
with a growing, randomised delay, logging each retry as a warning. If a step
still fails after the last attempt, many runs are writing at once: re-run the
failed jobs once the others have finished. Any other error fails the step at
once with the CLI's message.

### Azure — `Insufficient privileges to complete the operation` on `azuread_app_role_assignment` during apply

The template assigns the environment's end-to-end test client to the
`E2E.Access` role of the sign-in app. That call (`POST
/servicePrincipals/{id}/appRoleAssignedTo` on Microsoft Graph) is not covered
by `Application.ReadWrite.OwnedBy`: the SP also needs
`AppRoleAssignment.ReadWrite.All` and `Application.Read.All` as Graph
application permissions with admin consent. Both are granted in *step 3 —
Allow the SP to manage its own federated credentials* of the
[Azure setup guide](setup-azure.md), with the same `az rest` loop.

### Azure — `AuthorizationFailed` on `Microsoft.Authorization/roleAssignments/write` during apply

Terraform tried to create a role assignment — on the standard setup that is
exactly one scenario: the app pulls its image from **Azure Container
Registry with managed identity**, and the webapp template grants the app's
identity `AcrPull` on the registry. The baseline roles (`Contributor` +
`Storage Blob Data Contributor`) deliberately cannot create role
assignments.

Fix: add the constrained delegation grant from the setup guide's *Only if
your apps pull from Azure Container Registry with managed identity* section
— `Role Based Access Control Administrator` with the `AcrPull`-only
condition from `setup/azure-policies/`. Do **not** assign
`User Access Administrator` to get past it: that reopens the
grant-anyone-anything power the baseline removed.

### `Verify plan attestation` fails: `tfplan has no plan attestation from this run`

The `apply` job only consumes a plan whose provenance attestation was signed
by the provision workflow **in the same run**. Two causes:

- **The `Attest plan` step did not run or failed** in the `plan` job — check
  that job first. The usual reason is a permissions change: the workflow needs
  `id-token: write`, `attestations: write` and `artifact-metadata: write`, and
  an organization policy can cap the `GITHUB_TOKEN` permissions below that. The
  fix is on the organization's Actions settings, not in the workflow.
- **`found: …` lists a different run** — the artifact does not come from this
  run. That is the situation the gate exists for; re-run the whole workflow
  rather than re-running the `apply` job alone.

Private repositories need a plan that includes artifact attestations; the
public platform repository does not.

### Both clouds — teardown destroy `Skipped (infra repo not found; N resources in state)`

A teardown destroys an environment with `tofu destroy`, using the
configuration in the application's infrastructure repository. It first reads
the environment's state straight from the state backend and decides:

| State | Infrastructure repository | Destroy |
|---|---|---|
| missing, or no managed resources | either | skipped: `Nothing to destroy (no state)` / `(empty state)` |
| lists resources | present | runs from the repository |
| lists resources | gone | **skipped**: the job fails and the state is kept |

Without the repository the platform does not know the environment's exact
configuration, so it destroys nothing it would have to guess. The rest of the
teardown still runs: the [sweep report](#both-clouds--reading-the-teardown-sweep-report)
lists what is left, the resource group is deleted, and the GitHub Environment
and OIDC access are removed. What that leaves depends on the cloud:

- **Azure**: deleting the resource group removes everything inside it. The
  sweep lists what lives outside it: app registrations (the teardown deletes
  these too), custom hostname DNS records, and Key Vault access policies or
  role assignments held by the group's managed identities.
- **AWS**: the resource group is only a saved tag query, so the whole
  environment keeps running (ECS, load balancer, VPC with its NAT gateway,
  Cognito, IAM roles). The teardown does not deregister task definitions or
  delete log groups either, because the environment is still running. The sweep
  lists every resource with a delete command.

The state stays in the backend, and every later teardown of the environment
skips its destroy and fails the same way; the delete-all workflows keep the
state backend while an environment's teardown fails. To finish the teardown:

- **AWS**: either re-run the provisioning workflow for the environment, pinning
  `infra_template_ref` to the template revision it was provisioned from when
  known, then re-run the teardown, which then destroys from the recreated
  repository; or delete the listed resources by hand.
- **Azure**: delete the listed resources outside the group by hand. Do not
  re-provision: the resource group is already gone, so the apply recreates the
  environment, the Key Vault comes back from soft delete with its old access
  policies and secrets, and the apply fails on them as already existing.

After deleting by hand, delete the environment's state so the next teardown
finds nothing to destroy. The teardown's `Check state and infra repo` step logs
its location on the `State:` line:

```bash
# AWS
aws s3 rm "s3://<tfstate-bucket>/<env>/terraform.tfstate"

# Azure
az storage blob delete --auth-mode login --account-name <storage-account> \
  --container-name tfstate --name "<env>/terraform.tfstate"
```

Repositories are deleted last, after the teardown has finished, so this
should only happen when they were deleted early or a provisioning run
failed after the state backend was created but before the repository existed.

### Both clouds — reading the teardown sweep report

Every single-environment teardown ends with a sweep of what is left of the
environment. The report is in the run summary and in the
`teardown-report-<env>` artifact (Markdown plus the raw JSON). It never
deletes anything itself.

- **`Nothing left`**: the sweep found no resource of the environment. This
  is the expected result after a clean destroy.
- **`N resource(s) of this environment are left`**: each table row gives the
  resource's type, name, ID and a command that deletes it by hand. On AWS,
  delete in dependency order: ECS services, the load balancer and NAT gateway
  first, then the rest of the VPC.
- **`The sweep could not list everything`**: a listing failed, and the
  warning under that section says which one and why. An empty table there
  proves nothing; check by hand or re-run the failed jobs.

Each cloud lists by its own grouping, and the report says what that grouping
cannot see:

| Cloud | What is listed | What is not seen |
|---|---|---|
| Azure | the resource group's contents, listed before the group is deleted (they go with it, unless the deletion fails); app registrations; DNS records tagged for the environment; access policies and role assignments of the group's identities | resources created outside the group under other names; soft-deleted Key Vaults, which are expected |
| AWS | resources carrying the resource group's tags (`application`, `environment`, `platform`), queried through the tagging API; the environment's IAM roles | untagged resources AWS creates itself (Container Insights log group, CodeDeploy task sets, network interfaces); resources the app added without the tags or in another region |

The AWS tagging API keeps listing a resource for several minutes after it is
deleted, so the sweep asks each entry's own service whether it still exists
and leaves out the ones confirmed gone. An entry is kept when the check fails
or its type is not checked (KMS keys, for example): check that it still exists
before deleting it by hand.

### Azure — teardown `OpenTofu destroy` fails or reports `Incomplete (N left in state)`

The Azure teardown first runs `tofu destroy` against the environment's state,
as the platform identity, and retries it once. When it still fails, the
resource group is deleted anyway and the GitHub Environment and OIDC cleanup
still run, but the run ends failed and the environment's state blob is
**kept**: it lists the resources that may remain outside the group, such as
app registrations, DNS records in the zone's resource group, or access
policies on another vault. The destroy job's log lists them.

Fix the cause shown in the log, then re-run the failed jobs: the destroy works
from the kept state and removes what is left. Once it completes, the state
blob is removed as usual.

`Failed (state unreadable)` means `tofu state list` could not read the state
blob, most often because the platform identity's login was refused (for
example a federated credential created moments before the run). The
group is still deleted; re-run the failed jobs once access works.

`Skipped (infra repo not found; N resources in state)` means the
infrastructure repository was deleted before the teardown: see
[teardown destroy skipped](#both-clouds--teardown-destroy-skipped-infra-repo-not-found-n-resources-in-state).

### Azure — apply fails with `already exists` on a custom hostname DNS record

```text
Error: A resource with the ID ".../dnsZones/<domain>/CNAME/<app>.<env>" already exists -
to be managed via Terraform this resource needs to be imported into the State.
```

(or the same for `TXT/asuid.<app>.<env>`). The public zone of `main_domain`
already holds a record with the name this environment needs, and the
platform didn't create it for this application and environment: it was made
by hand, by another tool, or left by an earlier application with the same
name whose teardown did not remove it. Provisioning never takes over
such a record. Find out who owns it:

```bash
az network dns record-set list -g <zone-rg> -z <domain> \
  --query "[?contains(name, '<app>.<env>')].{name:name, type:type, metadata:metadata}" -o table
```

If it is a leftover of this application, delete it and re-run the
provisioning workflow. Otherwise choose another application name or root
domain.

### Azure — custom hostname records remain in the public DNS zone after teardown

The public zone of `main_domain` lives in its own resource group, so deleting
the environment's group does not remove the app's records there. `tofu
destroy` removes them, and the teardown's *Delete public DNS records* step
catches what destroy left: the `<app>.<env>` CNAME (dev) and the
`asuid.<app>.<env>` TXT, both only when their `app` / `environment` metadata
matches, and any `_acme-challenge.<app>.<env>` TXT left by an interrupted
certificate issuance. The per-environment summary lists what it removed. A
missing zone or record is not an error, so re-running the teardown is safe.

The step runs only when the teardown is given `main_domain`. A teardown
dispatched without it leaves the records in place. Re-run the
single-environment teardown with `main_domain` set (and
`dns_zone_resource_group_name`, if the zone name is ambiguous), or delete them
by hand:

```bash
az network dns record-set list -g <zone-rg> -z <domain> \
  --query "[?contains(name, '<app>.<env>')].{name:name, type:type, metadata:metadata}" -o table
az network dns record-set txt   delete -g <zone-rg> -z <domain> -n asuid.<app>.<env> --yes
az network dns record-set cname delete -g <zone-rg> -z <domain> -n <app>.<env> --yes
```

A record with one of those names that is not tagged for this application and
environment is not part of the teardown: the step leaves it in place, logs
only that it is not managed by this application, and does not count it as an
error. When nothing was removed, the summary reads `none left in zone for
this application`. An error in the summary means a record of this
application could not be read or deleted; the log names it.

After a full teardown, no record whose name ends in `<app>.dev`,
`<app>.staging` or `<app>.prod` should remain in the zone.

### Azure — `Delete resource group` fails with `deletion … failed after N min: …ResourceGroupDeletionBlocked…`

The teardown's wait watches the deletion's outcome, not only whether the
group still exists: when Azure Resource Manager rolls the group back to
`provisioningState=Succeeded`, the job reads the failed
`resourceGroups/delete` event from the activity log and stops with its
message. The usual cause is an orphaned entry in the ARM index — a resource
the index still lists but whose provider answers `NotFound` — which blocks
the whole group deletion.

Fix: recreate a resource with the **same name and type** in that group (a
minimal one is enough), then delete it explicitly; the index entry is
refreshed and a re-run of the teardown completes. If the message names a
resource lock instead, remove the lock and re-run.

An App Service plan that still counts a site that no longer exists is handled
by the teardown itself: before deleting the group, and again if the deletion
stops, the job looks for a plan whose site count is above zero with no web app
on it, changes its SKU (which resets the count), deletes the plan and requests
the group deletion once more. The run log shows it as a warning naming the
plan. If the same plan is still reported afterwards, run
`az appservice plan update --ids <plan id> --sku B1` and
`az appservice plan delete --ids <plan id> --yes` by hand, then re-run the
failed job.

Long deletions on their own are not a failure mode any more: the wait
re-authenticates to Azure every 30 minutes with a fresh OIDC token
(`azure/login`'s original assertion cannot be redeemed after the first access
token expires, which used to surface as `AADSTS700024` on slow deletions) and
gives up only after three hours, naming the group's last known state.

### Azure — the container never starts: unauthorized pull from a private registry

The app does not come up and its container log reports an unauthorized or
denied response from the registry. The image is in a private username + token
registry (for example a GHCR package of a private repository) and App Service
could not authenticate the pull. Check, in order:

1. Both `azure_registry_username_secret_id` and
   `azure_registry_password_secret_id` reached the run that **created** the
   app — inputs, `client_payload` keys, or the
   `PROVISION_AZURE_REGISTRY_USERNAME_SECRET_ID` /
   `PROVISION_AZURE_REGISTRY_PASSWORD_SECRET_ID` repository variables.
   Reconcile runs do not change the registry settings of an existing app.
2. The token secret holds the bare token, and the token has `read:packages`
   and can read *that* package (the token owner must have access to the
   application repository or its package).
3. The vault uses access policies, is in the workloads' subscription, and
   lists the app's managed identity with `Get` on secrets
   (`az keyvault show --name <vault> --query properties.accessPolicies`); the
   secret names in the resource IDs match the stored secrets.
4. Both references resolve: `az rest --method get --url
   "https://management.azure.com/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Web/sites/<app>/config/configreferences/appsettings?api-version=2023-12-01"`
   lists `DOCKER_REGISTRY_SERVER_USERNAME` and
   `DOCKER_REGISTRY_SERVER_PASSWORD` with status `Resolved`; any other
   status names the problem (missing secret, no access). Right after a
   settings change a reference can take a minute to resolve: restart the app
   once before digging further.

A 404 from the registry is a different problem: the image or tag does not
exist. Preflight catches a missing GHCR repository and a missing tag of a
public image; a tag of a private image cannot be checked anonymously, so a
mistyped tag also surfaces here — check the image reference as well.

### AWS — tasks stop with `CannotPullContainerError` (401 / 403 from the registry)

The service never reaches a steady state and every stopped task reports
`CannotPullContainerError` with an unauthorized or forbidden status from the
registry. The image is in a private registry (for example a GHCR package of a
private repository) and ECS could not authenticate the pull. Check, in order:

1. `aws_registry_secret_arn` reached the run — an input, `client_payload`
   key, or the `PROVISION_AWS_REGISTRY_SECRET_ARN` repository variable. With
   none of them the task definition carries no `repositoryCredentials` and
   ECS pulls anonymously, which private packages refuse.
2. The secret's value is `{"username": ..., "password": ...}` and the token
   has `read:packages` and can read *that* package (the token owner must have
   access to the application repository or its package).
3. The secret is readable by the task execution role — the template grants
   `secretsmanager:GetSecretValue` on the ARN it is given; a customer-managed
   KMS key additionally needs `registry_credentials_kms_key_arn`.

A 404 from the registry is a different problem: the image or tag does not
exist. Preflight catches a missing GHCR repository and a missing tag of a
public image; a tag of a private image cannot be checked anonymously, so a
mistyped tag also surfaces here — check the image reference as well.

### AWS — `Not authorized to perform sts:AssumeRoleWithWebIdentity`

Raised in the **application** repo's deploy workflow, on
`aws-actions/configure-aws-credentials` — not in the platform repo. The IAM
role's trust policy has no subject matching
`repo:<owner>/<app>:environment:<env>`.

Check, in order:

1. Is the subject actually there?

   ```bash
   aws iam get-role --role-name <role> --query 'Role.AssumeRolePolicyDocument'
   ```

2. Does the subject **format** match? A repo created after July 15, 2026
   presents `repo:<owner>@<owner-id>/<app>@<repo-id>:environment:<env>` —
   a legacy-format entry (or a `repo:<owner>/*` wildcard) never matches it.
   See the format section above.
3. Did the `configure-oidc-trust` job run, or was it skipped? Skipped means it
   was an infra-only run.
4. Did it fail with *"has no statement federating
   token.actions.githubusercontent.com"*? Then the one-time AWS setup was
   never completed: the GitHub OIDC identity provider and the role's trust
   statement must exist before the workflow can add subjects to them. The
   workflow deliberately refuses to invent a trust statement — getting that
   wrong is a security problem, not a convenience.

The role also needs `iam:GetRole` and `iam:UpdateAssumeRolePolicy` **on
itself**. Easy to miss, because every other part of the pipeline works without
them.

### AWS — a trust subject registered earlier has disappeared

The assume-role policy is a single document, frequently shared by several
applications, and registering a subject is a read-modify-write. Concurrent
writers lose updates: last write wins.

Handled within one run — `configure-oidc-trust` sets `max-parallel: 1`, so an
app's own `dev`/`staging`/`prod` serialise, and the teardown workflows do the
same. **Not** handled: two *different* applications provisioning or being
retired at the same time against the same role. Provision and retire apps that
share a role one at a time.

### AWS — `AccessDenied` / `not authorized to perform <action>` mid-run under the scoped policy baseline

With the scoped policies from the setup guide (instead of a broad managed
policy), an authorization error in a previously green step means the
infrastructure template has evolved past the policy set — for example a new
service, a new IAM role name prefix, or a managed-policy attachment the
`PlatformEngScopedIAM` conditions don't list yet.

The error names the exact action and resource. Extend the matching policy
document under `setup/aws-policies/`, then roll it out as a new default
version — no detach/reattach needed:

```bash
aws iam create-policy-version \
  --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/<policy-name>" \
  --policy-document file:///tmp/<updated-policy>.json \
  --set-as-default
```

Do **not** fall back to `AdministratorAccess` to get past a single denied
action; IAM keeps only five policy versions, so prune old ones with
`aws iam delete-policy-version` if the create is refused.
