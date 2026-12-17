#!/usr/bin/env bash
# open-tracking-issue.sh — opens the per-run tracking issue of the
# provisioning workflows in the infrastructure or the application repository.
#
# The title names the run type, application, cloud, environments, date and
# run number: unique per run and readable outside the repository. The run's
# outcome is added later as a comment (run-outcome.sh).
#
# Usage: open-tracking-issue.sh <infra|app>
#
# Inputs via environment:
#   REPO_FULL           owner/name of the repository the issue is opened in
#   REPO_EXISTED        'false' on a first run (Provision run), else Reconcile run
#   TEMPLATE_REPO       owner/name of the template the repository came from
#   APP_NAME            application name
#   CLOUD               cloud label shown to readers: Azure, AWS or GCP
#   REGION              cloud region
#   ENVIRONMENTS_JSON   JSON array of the run's environments
#   INFRA_SHA           commit every job of the run uses               (infra)
#   INFRA_TEMPLATE_REF  pinned template ref, or empty                  (infra)
#   INFRA_TEMPLATE_SHA  commit the pinned ref resolved to, or empty    (infra)
#   GITHUB_SERVER_URL, GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_NUMBER
#                       the platform run (set by the runner)
#   GH_TOKEN            token allowed to open issues in REPO_FULL
#   DRY_RUN             'true' prints title and body instead of opening the issue
#
# Outputs (GITHUB_OUTPUT): number, url.
#
# Requires: jq, gh.

set -euo pipefail

KIND="${1:-}"
case "$KIND" in
  infra|app) ;;
  *) echo "::error::Usage: open-tracking-issue.sh <infra|app>" >&2; exit 2 ;;
esac

: "${REPO_FULL:?}" "${REPO_EXISTED:?}" "${TEMPLATE_REPO:?}" "${APP_NAME:?}"
: "${CLOUD:?}" "${REGION:?}" "${ENVIRONMENTS_JSON:?}"
: "${GITHUB_SERVER_URL:?}" "${GITHUB_REPOSITORY:?}" "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_NUMBER:?}"
if [[ "$KIND" == "infra" ]]; then : "${INFRA_SHA:?}"; fi

ENV_LIST=$(jq -r 'join(", ")' <<<"$ENVIRONMENTS_JSON")
RUN_URL="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
REPO_LINK="[\`${REPO_FULL}\`](https://github.com/${REPO_FULL})"

if [[ "$KIND" == "infra" ]]; then
  REPO_LABEL="Infrastructure repository"
  RECONCILE_NOTE="Terraform will reconcile ${CLOUD} against the repo's current canonical contents."
  FOLLOW_UP="plan, apply and verify results"
else
  REPO_LABEL="Application repository"
  RECONCILE_NOTE="environment configuration will be reconciled."
  FOLLOW_UP="environment settings, CI/CD details"
fi

if [[ "$REPO_EXISTED" == "false" ]]; then
  RUN_TYPE="Provision run"
  REPO_LINE="${REPO_LABEL} ${REPO_LINK} created from template [\`${TEMPLATE_REPO}\`](https://github.com/${TEMPLATE_REPO})."
else
  RUN_TYPE="Reconcile run"
  REPO_LINE="${REPO_LABEL} ${REPO_LINK} already existed — ${RECONCILE_NOTE}"
fi

TITLE="${RUN_TYPE} — ${APP_NAME} (${CLOUD}) / ${ENV_LIST} — $(date -u +%F) · run #${GITHUB_RUN_NUMBER}"

BODY_FILE=$(mktemp)
trap 'rm -f "$BODY_FILE"' EXIT
{
  echo "# ${RUN_TYPE} — \`${APP_NAME}\` / ${ENV_LIST}"
  echo
  echo "Triggered by [#${GITHUB_RUN_ID}](${RUN_URL})."
  echo
  echo "## ${REPO_LABEL}"
  echo
  echo "${REPO_LINE}"
  if [[ "$KIND" == "infra" ]]; then
    echo
    echo "Commit: [\`${INFRA_SHA:0:7}\`](https://github.com/${REPO_FULL}/commit/${INFRA_SHA}) — every job of this run scans, plans, applies and verifies this commit."
    if [[ -n "${INFRA_TEMPLATE_SHA:-}" ]]; then
      echo
      echo "Template ref \`${INFRA_TEMPLATE_REF:-}\` resolved to [\`${INFRA_TEMPLATE_SHA:0:7}\`](https://github.com/${TEMPLATE_REPO}/commit/${INFRA_TEMPLATE_SHA})."
    fi
  fi
  echo
  echo "Cloud: ${CLOUD} · Region: \`${REGION}\`"
  echo
  echo "Environments in scope: ${ENV_LIST}"
  echo
  echo "_The outcome of this run — ${FOLLOW_UP}, or the stage that did not succeed — will be added in a follow-up comment._"
} > "$BODY_FILE"

if [[ "${DRY_RUN:-}" == "true" ]]; then
  echo "$TITLE"
  cat "$BODY_FILE"
  exit 0
fi

URL=$(gh issue create -R "$REPO_FULL" --title "$TITLE" --body-file "$BODY_FILE")
{
  echo "url=${URL}"
  echo "number=${URL##*/}"
} >> "${GITHUB_OUTPUT:?}"
