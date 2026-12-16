---
title: Contributing
---

<!--
Pages mirror of the repo's top-level CONTRIBUTING.md. Keep both in sync.
The canonical copy is at the repo root; this one is published as part of
the GitHub Pages documentation site.
-->

[← back to home](index.md)

Thanks for your interest in improving this platform. This document explains
how to propose changes, the standards we hold the code to, and what reviewers
will look for.

By participating in this project you agree to abide by basic norms of
respectful, inclusive, professional communication. Be kind, assume good
intent, and give constructive feedback.

## Ways to contribute

- **Report a bug or rough edge.** Open an issue with reproduction steps, the
  workflow run URL (or a redacted log excerpt), and what you expected to
  happen. Don't paste subscription IDs, tenant IDs, or service principal
  identifiers — redact them as `<sub-id>`, `<tenant-id>`, etc.
- **Suggest an improvement.** Open an issue describing the use case before
  writing code, especially for new modules, new variables on existing
  modules, or changes to environment policies (SKUs, autoscale, networking).
  Alignment up-front avoids wasted work.
- **Submit a pull request.** Small, focused PRs get reviewed and merged
  faster. If your change is large, split it.

## Before you start

- Search existing issues and PRs — your idea may already be in flight.
- For non-trivial changes, open an issue first and wait for a 👍 from a
  maintainer before investing time. We may have constraints (security,
  compliance, cost) that aren't obvious from the code.
- Fork the repository and work on a topic branch named after the change,
  e.g. `feat/postgres-module`, `fix/checkov-skip-justification`.

## Development workflow

### Prerequisites

- Terraform `>= 1.9`
- Azure CLI `>= 2.60`
- Checkov (`pip install checkov`)
- Bash 4+ (for the bootstrap script)

### Local validation

Run the same checks CI runs, before you push:

```bash
# Clone the generated infra repo (<app-name>-infra) and run checks there.
git clone https://github.com/<org>/<app-name>-infra.git
cd <app-name>-infra

# Format
tofu fmt -recursive terraform/

# Validate every environment
for env in dev staging prod; do
  (cd terraform/environments/$env && tofu init -backend=false && tofu validate)
done

# Security scan — match the per-env split CI uses.
# Prod runs against the strict baseline:
checkov -d terraform/environments/prod --framework terraform --config-file .checkov.yaml
# Dev and staging run against the relaxed baseline (skips 212, 222, 225):
for env in dev staging; do
  checkov -d terraform/environments/$env --framework terraform --config-file .checkov.nonprod.yaml
done
```

## Creating New Infrastructure Archetypes

To support a new infrastructure pattern (e.g., Kubernetes, managed databases, serverless):

1. **Create a new template repo**

- Name: `template-terraform-{provider}-{archetype}`, e.g., `template-terraform-azure-aks`
- Structure: Same as `template-terraform-azure-webapp` — `terraform/environments/{dev,staging,prod}` + `terraform/modules/*`
- Add `.checkov.yaml` (prod baseline) and `.checkov.nonprod.yaml` (dev/staging baseline)
- Add `README.md` explaining the archetype, modules, and environment-specific settings

1. **Terraform modules**

- Each environment's `main.tf` should be minimal — primarily module calls
- Modules (`monitoring`, `networking`, `database`, etc.) contain the actual resources
- Use locals for common naming/tagging conventions
- Document all variables and outputs

1. **Checkov compliance**

- Start with production-strict baseline in `.checkov.yaml`
- In `.checkov.nonprod.yaml`, skip checks only when dev/staging genuinely has different requirements
- Justify skipped checks with comments referencing why (cost, non-applicable to archetype, TODO, etc.)

1. **Make it a public template repo**

- Enable GitHub Pages if you want to document the archetype
- Ensure all Terraform files work standalone (no dependencies on workshop-platform-eng)

1. **Integration with provision-infrastructure.yml**

- No code changes needed — the workflow accepts `infra_template_repo` as a parameter
- Just provide the new template repo when triggering a provision

### Documenting Terraform checks

If Checkov reports a finding you believe is a false positive or genuinely not
applicable, **document the rationale in `.checkov.yaml`** alongside the skip
entry. Reviewers will reject blanket skips.

Likewise, if new checks are advised for the new archetype, **document the rationale**,
too. That will help reviewers to understand the reason behind the new check
enforcement.

### Testing infrastructure changes

There is no automated end-to-end test harness yet. For changes that touch
the Terraform modules, please:

1. Run `tofu plan` against a real Azure subscription you control.
2. Attach the relevant excerpt of the plan output to the PR description.
3. Note any resource replacements (`-/+`) explicitly — they often hide
   downtime or data loss.

For changes that only touch documentation, scripts, or workflow YAML, no
infrastructure run is required, but explain how you verified the change.

## Coding standards

### Terraform

- One concern per module. Modules expose narrow, well-typed inputs and
  outputs; they don't reach across to siblings.
- Every variable must have a `description` and a `type`. Use `validation`
  blocks for inputs with constrained values (enums, regex).
- Resource names follow `<type>-<app>-<env>` (e.g. `app-myapp-prod`).
- Tag every taggable resource with at least `application`, `environment`,
  `managed-by`, `platform`.
- No hardcoded secrets, no hardcoded subscription IDs, no hardcoded tenant
  IDs anywhere in the Terraform code.
- Prefer `for_each` over `count` for resource collections; use `count` only
  for boolean toggles.
- `lifecycle.ignore_changes` is allowed only with a one-line comment
  explaining why.

### Shell scripts

- `set -euo pipefail` at the top.
- Idempotent by default: every `create` is preceded by an existence check.
- Fail loudly with a clear error message; don't swallow `az` errors.
- All inputs come from named flags (`--app-name`, never positional), and
  required flags are validated up-front.

### GitHub Actions workflows

- Reference every third-party action by its exact release tag, defined once
  per workflow: the top-level `env:` block anchors each version
  (`PIN_CHECKOUT: &checkout actions/checkout@v6.1.0`) and steps alias it
  (`uses: *checkout`). Every workflow uses the same release of an action, so
  the blocks can be compared side by side.
- `.github/workflows/actions.lock` maps each release to the commit that runs,
  including actions that composite actions call. After editing a version by
  hand, run `gh actions-lock` (extension `github/gh-actions-lock`) and commit
  the lockfile; `gh actions-lock --verify-local` checks it offline. The
  runner refuses a workflow whose actions are missing from the lockfile.
- Dependabot proposes updates as pull requests that change the version and
  the lockfile together. A Checkov action upgrade changes the scanner
  version, so review it against the per-environment check baseline before
  merging.
- The OpenTofu version is pinned to an exact release in the same block
  (`TOFU_VERSION`) and read by every `setup-opentofu` step. Keep it identical
  across workflows and within the templates' `required_version` constraint;
  bumps are deliberate, reviewed changes.
- Set the smallest `permissions:` block that works. Default to read-only at
  the workflow level and grant write per-job when strictly needed.
- Don't print secrets. For genuinely sensitive values arriving as inputs,
  scope them to the step that consumes them rather than emitting them as
  job outputs — GitHub blanks any value masked with `::add-mask::` before
  it crosses a job-output boundary, which silently breaks downstream jobs.
  Subscription / tenant / client GUIDs are **identifiers, not secrets** in
  an OIDC flow (the federated credential's subject claim is what
  authorises) — don't mask them.
- Prefer OIDC over long-lived credentials.

### Commit messages

We loosely follow Conventional Commits — the `type(scope): subject` form is
helpful but not strictly enforced. Examples:

- `feat(webapp): add support for managed certificate binding`
- `fix(bootstrap): handle pre-existing storage accounts without TLS 1.2`
- `docs(readme): clarify federated credential subjects`

Write the body in the imperative mood and explain *why* the change exists,
not *what* it does — the diff already shows the what.

## Pull request checklist

Before requesting review:

- [ ] `tofu fmt -recursive terraform/` passes in the infra repo
- [ ] `tofu validate` passes in every touched environment
- [ ] Checkov passes (or new skips are documented in `.checkov.yaml`)
- [ ] The PR description states the motivation and lists user-visible changes
- [ ] Any new variable, output, or input is documented in the relevant module
- [ ] No subscription IDs, tenant IDs, or other identifiers are committed

PRs that change defaults or remove variables must call this out clearly under
a `Breaking changes` heading in the description.

## Security

If you believe you've found a security issue, **do not open a public issue**.
Email the maintainers privately at `security@<your-domain>` with reproduction
details, and give us a reasonable window to respond before public disclosure.

## License

By contributing, you agree that your contributions will be licensed under the
project's [MIT license]({{ site.github.repository_url }}/blob/main/LICENSE).
