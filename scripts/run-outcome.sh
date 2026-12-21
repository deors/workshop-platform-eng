#!/usr/bin/env bash
# run-outcome.sh — outcome reporting for the provisioning workflows.
#
# Renders, as Markdown on stdout, the follow-up comments on the run's two
# tracking issues and the platform-side Run report. Every rendering states the
# run's result; when the run did not succeed it names the first stage that did
# not succeed, lists every stage's outcome and tells the application team to
# ask the platform team for support with the run link. Tracking issues are
# never closed here: the application team closes them.
#
# Stage outcomes come from the jobs of the current run attempt. Jobs still in
# progress (this one, and a reporting job running alongside it) are left out,
# so the reporting jobs must run after every other job. A missing plan,
# verification, scan or access file is reported as unavailable, never fatal.
#
# Usage: run-outcome.sh <infra-comment|app-comment|report>
#
# Inputs via environment:
#   CLOUD              cloud label shown to readers: Azure, AWS or GCP  (all)
#   REGION             cloud region                                      (all)
#   RUN_URL            URL of this workflow run                          (all)
#   RUN_ID             id of this workflow run                           (all)
#   JOBS_FILE          jobs of the run as JSON, [{name, status, conclusion,
#                      completed_at}]; when unset they are read from the
#                      Actions API (GH_TOKEN with actions: read,
#                      GITHUB_REPOSITORY, GITHUB_RUN_ID)                 (all)
#   APP_ISSUE_URL      the run's app repo tracking issue, if any        (infra-comment, report)
#   INFRA_ISSUE_URL    the run's infra repo tracking issue, if any      (app-comment, report)
#   ENVIRONMENTS_JSON  JSON array of the run's environments              (infra-comment)
#   INFRA_REPO_EXISTED true on a reconcile run                           (infra-comment)
#   PLANS_DIR          holds <env>/plan-output.txt     (default: plans)  (infra-comment)
#   VERIFY_DIR         holds <env>/verify-summary.txt  (default: verify) (infra-comment)
#   CHECKOV_DIR        holds <env>/checkov-summary-<env>.txt (default: checkov) (infra-comment)
#   REPO_EXISTED       true on a reconcile run                           (app-comment)
#   ENV_RESULT         result of the configure-environments job          (app-comment)
#   IDENTITY_LABEL     name of the cloud identity stage, e.g. Federated credentials (app-comment)
#   IDENTITY_RESULT    result of the cloud identity job                  (app-comment)
#   CI_RUN_ID, CI_RUN_URL, CI_CONCLUSION  observed CI run, if any       (infra-comment, app-comment)
#   CI_RETRIED         true when the observed CI run was rerun after the
#                      allowed-actions policy rejected it at set-up      (app-comment, report)
#   ACCESS_DIR         holds access-summary-<env>.md   (default: access) (app-comment, report)
#
# Requires: jq; gh when JOBS_FILE is unset.

set -euo pipefail

MODE="${1:-}"
case "$MODE" in
  infra-comment|app-comment|report) ;;
  *) echo "::error::Usage: run-outcome.sh <infra-comment|app-comment|report>" >&2; exit 2 ;;
esac

: "${CLOUD:?}" "${REGION:?}" "${RUN_URL:?}" "${RUN_ID:?}"

# ── Job results ─────────────────────────────────────────────────────────────
JOBS='null'
if [[ -n "${JOBS_FILE:-}" ]]; then
  JOBS=$(jq -c 'if type == "array" then . else null end' "$JOBS_FILE" 2>/dev/null || echo null)
else
  ERR_FILE=$(mktemp)
  if RAW=$(gh api --paginate \
             "repos/${GITHUB_REPOSITORY:?}/actions/runs/${GITHUB_RUN_ID:?}/jobs?filter=latest&per_page=100" \
             --jq '.jobs[] | {name, status, conclusion, completed_at}' 2>"$ERR_FILE"); then
    JOBS=$(jq -cs '.' <<<"$RAW")
  else
    echo "::warning::Could not read the jobs of this run, stage results will be reported as unavailable: $(tr '\n' ' ' <"$ERR_FILE")" >&2
  fi
  rm -f "$ERR_FILE"
fi

# The reporting jobs never judge themselves; the Run report runs last and
# does report on the two comment jobs.
if [[ "$MODE" == "report" ]]; then
  EXCLUDE='["Run report"]'
else
  EXCLUDE='["Run report", "Comment on infra issue", "Comment on app issue"]'
fi

# Pipeline order of the stages; stages not listed follow in API order.
STAGE_ORDER='[
  "Resolve inputs", "Preflight checks", "Create infrastructure repo",
  "Create infra repo issue", "Checkov", "OpenTofu fmt check",
  "Bootstrap tfstate storage", "Bootstrap tfstate bucket",
  "Plan", "Apply", "Verify", "Create application repo", "Create app repo issue",
  "Comment on infra issue", "Configure env",
  "Federated credential", "OIDC trust", "Workload identity",
  "Observe CI in app repo", "Comment on app issue"
]'
ENV_ORDER='["dev", "staging", "prod"]'

# Completed jobs only, each split into stage ("Plan") and environment ("dev"),
# in pipeline order. Matrix legs are named "<stage> · <env>", reusable-workflow
# jobs add " / <inner job>"; a matrix that never expanded keeps its "${{ … }}"
# name.
STAGES=$(jq -c --argjson exclude "$EXCLUDE" --argjson order "$STAGE_ORDER" --argjson envs "$ENV_ORDER" '
  if . == null then null else
  [ .[]
    | select(.status == "completed")
    | select(.name as $n | $exclude | index($n) | not)
    | (.name | sub(" / .*$"; "")) as $base
    | ($base | capture("^(?<stage>.*?) · (?<env>.*)$") // {stage: $base, env: ""}) as $p
    | { stage: $p.stage,
        env: (if ($p.env | test("\\$\\{\\{")) then "" else $p.env end),
        name: $base,
        conclusion: (.conclusion // "unknown"),
        completed_at: (.completed_at // "") }
  ]
  | sort_by(
      (.stage as $s | $order | index($s) // ($order | length)),
      (.env as $e | $envs | index($e) // ($envs | length)))
  end' <<<"$JOBS")

JQ_DEFS='
  def bad: . as $c | ["success", "skipped", "neutral"] | index($c) | not;
  # One conclusion for several jobs: the first bad one, else success when
  # anything succeeded, else skipped.
  def aggregate: (map(select(bad)) | first)
                 // (if any(. == "success") then "success" else "skipped" end);
'

if [[ "$STAGES" == "null" ]]; then
  RESULT="unknown"
  FIRST_FAILED=""
else
  RESULT=$(jq -r "$JQ_DEFS"'
    [ .[].conclusion | select(bad) ] as $b
    | if ($b | length) == 0 then "success"
      elif all($b[]; . == "cancelled") then "cancelled"
      else "failure" end' <<<"$STAGES")
  FIRST_FAILED=$(jq -r "$JQ_DEFS"'
    [ .[] | select(.conclusion | bad) ] | sort_by(.completed_at) | first
    | if . == null then "" else "**\(.name)** (`\(.conclusion)`)" end' <<<"$STAGES")
fi

# A run whose only unsuccessful job is the observed CI run of the app repo,
# and whose CI run itself did not succeed, failed on the application's own
# code: the application team fixes it there. Any other observe-ci failure,
# including a CI run still in progress at the watch deadline, is the
# platform's.
CI_ONLY=false
if [[ "$RESULT" == "failure" ]] && jq -e "$JQ_DEFS"'
     [ .[] | select(.conclusion | bad) | .name ] == ["Observe CI in app repo"]' <<<"$STAGES" >/dev/null \
   && [[ -n "${CI_CONCLUSION:-}" && "$CI_CONCLUSION" != "success" && "$CI_CONCLUSION" != "error" && "$CI_CONCLUSION" != "watch_timeout" ]]; then
  CI_ONLY=true
fi

# Outcome of one stage in one environment: "", success, skipped or a bad
# conclusion.
env_result() {
  [[ "$STAGES" == "null" ]] && { echo ""; return; }
  jq -r --arg s "$1" --arg e "$2" "$JQ_DEFS"'
    [ .[] | select(.stage == $s and .env == $e) | .conclusion ]
    | if length == 0 then "" else aggregate end' <<<"$STAGES"
}

is_bad() { [[ -n "$1" && "$1" != "success" && "$1" != "skipped" && "$1" != "neutral" ]]; }

# ── Shared blocks ───────────────────────────────────────────────────────────
banner() {
  [[ "$RESULT" == "success" ]] && return
  echo "> [!WARNING]"
  case "$RESULT" in
    cancelled) echo "> **This run was cancelled.**" ;;
    unknown)   echo "> **The result of this run could not be read.** Check the run before relying on this summary." ;;
    *)         echo "> **This run did not succeed** (result: \`${RESULT}\`)." ;;
  esac
  if [[ -n "$FIRST_FAILED" ]]; then
    echo "> First stage that did not succeed: ${FIRST_FAILED}."
  fi
  echo
}

stage_table() {
  echo "## Stage results"
  echo
  if [[ "$STAGES" == "null" ]]; then
    echo "_Stage results are not available: the jobs of this run could not be read. See [the run](${RUN_URL})._"
    return
  fi
  echo "| Stage | Result |"
  echo "|---|---|"
  jq -r "$JQ_DEFS"'
    . as $all
    | reduce .[].stage as $s ([]; if index($s) then . else . + [$s] end)
    | .[] as $stage
    | [ $all[] | select(.stage == $stage) ] as $jobs
    | ($jobs | map(.env) | reduce .[] as $e ([]; if index($e) then . else . + [$e] end)) as $envs
    | if $envs == [""] then
        "| \($stage) | `\($jobs | map(.conclusion) | aggregate)` |"
      else
        "| \($stage) | " + ([ $envs[] as $e
            | "\(if $e == "" then "" else "\($e) " end)`\([ $jobs[] | select(.env == $e) | .conclusion ] | aggregate)`" ]
          | join(" · ")) + " |"
      end' <<<"$STAGES"
}

next_step() {
  if [[ "$CI_ONLY" == "true" ]]; then
    echo "The only stage that did not succeed is the CI run of the application repository, which the application team fixes there${CI_RUN_URL:+ (see [the CI run](${CI_RUN_URL}))}. Once it passes, verify the result on your side and close this issue."
  elif [[ "$RESULT" == "success" ]]; then
    echo "Verify the result on your side, then close this issue. If something does not work as expected, ask the platform team for support and include the link to [this run](${RUN_URL})."
  else
    echo "**Next step:** ask the platform team for support and include the link to [this run](${RUN_URL}). Leave this issue open; it records the attempt."
  fi
}

access_blocks() {
  local dir="${ACCESS_DIR:-access}" env found=false
  for env in dev staging prod; do
    [[ -f "${dir}/access-summary-${env}.md" ]] && found=true
  done
  [[ "$found" == "true" ]] || return 0
  echo
  echo "## Access"
  echo
  for env in dev staging prod; do
    if [[ -f "${dir}/access-summary-${env}.md" ]]; then cat "${dir}/access-summary-${env}.md"; fi
  done
}

# ── infra-comment ───────────────────────────────────────────────────────────
plan_counts() {
  # Prints "<add> <change> <destroy>" from a plan output, or "0 0 0".
  local line
  line=$(grep -E "^Plan: " "$1" | tail -1 || true)
  printf '%s %s %s\n' \
    "$(grep -oE '[0-9]+ to add'     <<<"$line" | grep -oE '^[0-9]+' || echo 0)" \
    "$(grep -oE '[0-9]+ to change'  <<<"$line" | grep -oE '^[0-9]+' || echo 0)" \
    "$(grep -oE '[0-9]+ to destroy' <<<"$line" | grep -oE '^[0-9]+' || echo 0)"
}

# Value of a key=value line in a summary file, "" when absent or not a count.
summary_value() {
  grep -E "^${1}=[0-9]+$" "$2" | tail -1 | cut -d= -f2 || true
}

infra_comment() {
  : "${ENVIRONMENTS_JSON:?}"
  local plans="${PLANS_DIR:-plans}" verify="${VERIFY_DIR:-verify}" scans="${CHECKOV_DIR:-checkov}"
  local statuses="" env plan_file verify_file scan_file p a v add change destroy changes scan
  local total_add=0 total_change=0 total_destroy=0 total_pass=0 total_fail=0
  local scan_pass=0 scan_fail=0 scan_skip=0
  local no_verify="" no_scan=""

  while IFS= read -r env; do
    [[ -z "$env" ]] && continue
    plan_file="${plans}/${env}/plan-output.txt"
    verify_file="${verify}/${env}/verify-summary.txt"
    scan_file="${scans}/${env}/checkov-summary-${env}.txt"
    p=$(env_result "Plan" "$env"); a=$(env_result "Apply" "$env"); v=$(env_result "Verify" "$env")

    changes=""
    add=0; change=0; destroy=0
    if [[ -f "$plan_file" ]]; then
      if grep -qE "^No changes\." "$plan_file"; then
        changes="no changes"
      else
        read -r add change destroy < <(plan_counts "$plan_file")
        changes="${add} to add, ${change} to change, ${destroy} to destroy"
      fi
    fi

    local line
    if [[ "$STAGES" == "null" ]]; then
      line="job results not available${changes:+ — plan: ${changes}}"
    elif is_bad "$p"; then
      line="**plan failed** (\`${p}\`)"
    elif [[ "$p" != "success" ]]; then
      line="**not planned** — an earlier stage did not succeed"
    elif is_bad "$a"; then
      line="**apply failed** (\`${a}\`)${changes:+ — planned: ${changes}}"
    elif [[ "$a" != "success" ]]; then
      line="**planned, not applied**${changes:+ — planned: ${changes}}"
    else
      total_add=$((total_add + add)); total_change=$((total_change + change)); total_destroy=$((total_destroy + destroy))
      if is_bad "$v"; then
        line="**applied, verification failed** (\`${v}\`)${changes:+ — applied: ${changes}}"
      elif [[ "$v" != "success" ]]; then
        line="**applied, not verified**${changes:+ — applied: ${changes}}"
      elif [[ ! -f "$plan_file" ]]; then
        line="applied and verified"
      elif [[ "$changes" == "no changes" ]]; then
        line="**no changes** (already up-to-date)"
      elif [[ "$add" -gt 0 && "$change" -eq 0 && "$destroy" -eq 0 ]]; then
        line="**created** (${add} resources added)"
      elif [[ "$add" -eq 0 && "$change" -gt 0 && "$destroy" -eq 0 ]]; then
        line="**refreshed** (${change} resources updated)"
      elif [[ "$add" -eq 0 && "$change" -eq 0 && "$destroy" -eq 0 ]]; then
        line="**no changes**"
      else
        line="applied (${add} added, ${change} changed, ${destroy} destroyed)"
      fi
    fi
    [[ -f "$plan_file" ]] || line+=" · plan output not available"

    scan=""
    if [[ -f "$scan_file" ]]; then
      local sp sf ss
      sp=$(summary_value passed "$scan_file"); sf=$(summary_value failed "$scan_file"); ss=$(summary_value skipped "$scan_file")
      if [[ -n "$sp" && -n "$sf" && -n "$ss" ]]; then
        scan="passed ${sp} · failed ${sf} · skipped ${ss}"
        scan_pass=$((scan_pass + sp)); scan_fail=$((scan_fail + sf)); scan_skip=$((scan_skip + ss))
      fi
    fi
    if [[ -n "$scan" ]]; then
      line+=" · Checkov: ${scan}"
    else
      line+=" · Checkov results not available"
      no_scan+="${no_scan:+, }${env}"
    fi
    statuses+="- \`${env}\` — ${line}"$'\n'

    if [[ -f "$verify_file" ]]; then
      total_pass=$((total_pass + $(grep -oE '^passed=[0-9]+' "$verify_file" | cut -d= -f2 || echo 0)))
      total_fail=$((total_fail + $(grep -oE '^failed=[0-9]+' "$verify_file" | cut -d= -f2 || echo 0)))
    else
      no_verify+="${no_verify:+, }${env}"
    fi
  done < <(jq -r '.[]' <<<"$ENVIRONMENTS_JSON")

  local heading closing
  if [[ "${INFRA_REPO_EXISTED:-}" == "false" ]]; then
    heading="Provision run summary"
    closing="Infrastructure provisioned and verified. The infra repo is the canonical source of truth — any changes committed there will be applied on the next provision run."
  else
    heading="Reconcile run summary"
    closing="Infrastructure reconciled against the current canonical contents of the infra repo. Resources were adjusted as needed; the deployed application is preserved across reconcile runs."
  fi

  echo "## ${heading}"
  echo
  banner
  echo "| Stage | Result |"
  echo "|---|---|"
  echo "| Provisioning | [#${RUN_ID}](${RUN_URL}) |"
  echo "| Cloud / region | ${CLOUD} · \`${REGION}\` |"
  echo "| Checkov scan | passed ${scan_pass} · failed ${scan_fail} · skipped ${scan_skip}${no_scan:+ · results not available for ${no_scan}} |"
  echo "| Resources changed | + ${total_add} · ~ ${total_change} · - ${total_destroy} |"
  echo "| Verification tests | passed ${total_pass} · failed ${total_fail}${no_verify:+ · results not available for ${no_verify}} |"
  if [[ -n "${APP_ISSUE_URL:-}" ]]; then
    echo "| Application tracking issue | ${APP_ISSUE_URL} |"
  fi
  echo
  echo "## Environment status"
  echo
  printf '%s' "$statuses"
  echo
  if [[ "$RESULT" == "success" ]]; then
    echo "$closing"
  else
    stage_table
  fi
  echo
  next_step
}

# ── app-comment ─────────────────────────────────────────────────────────────
app_comment() {
  local ci_status ci_cell heading closing
  ci_status="${CI_CONCLUSION:-skipped}"
  if [[ -n "${CI_RUN_URL:-}" ]]; then ci_cell="[\`${ci_status}\`](${CI_RUN_URL})"; else ci_cell="\`${ci_status}\`"; fi

  if [[ "${REPO_EXISTED:-}" == "false" ]]; then
    heading="Provision run summary"
    local ci_where="${CI_RUN_URL:-}"
    [[ -n "$ci_where" ]] || ci_where="the app repo's Actions tab"
    if [[ "${CI_CONCLUSION:-}" == "error" ]]; then
      closing="⚠️ The platform could not observe the CI run (conclusion: \`error\`): a GitHub API call failed — see the platform run's \`observe-ci\` job for the message. The CI run itself may still succeed; check ${ci_where} for its actual result."
    elif [[ "${CI_CONCLUSION:-}" == "watch_timeout" ]]; then
      closing="⚠️ The CI run did not complete within the platform's observation deadline (conclusion: \`watch_timeout\`). The CI run may still complete; check ${ci_where} for its actual result."
    elif [[ "${CI_CONCLUSION:-}" == "success" ]]; then
      closing="The application repository is now ready for development. Its README is still the template's — replace it with your application's. Every push to \`main\` runs CI and, on success, deploys to dev."
    elif [[ -n "${CI_CONCLUSION:-}" ]]; then
      closing="⚠️ The CI run did not succeed (conclusion: \`${CI_CONCLUSION}\`). Investigate ${CI_RUN_URL:-the CI run} and fix the failures before iterating on the application — pushes to \`main\` will keep failing until the issue is resolved. Re-run CI from the app repo's Actions tab once fixed; this platform run does not need to be re-invoked."
    else
      closing=""
    fi
  else
    heading="Reconcile run summary"
    # Mid-sentence: lowercase the label unless it starts with an acronym.
    local identity="${IDENTITY_LABEL:?}"
    if ! [[ "${identity%% *}" =~ ^[A-Z]+$ ]]; then
      identity="$(tr '[:upper:]' '[:lower:]' <<<"${identity:0:1}")${identity:1}"
    fi
    closing="Requested environment(s) reconciled. Environment settings and ${identity} have been updated. If you need a fresh deploy, run the CI workflow from the app repo's Actions tab."
  fi

  echo "## ${heading}"
  echo
  banner
  echo "| Stage | Result |"
  echo "|---|---|"
  echo "| Provisioning | [#${RUN_ID}](${RUN_URL}) |"
  if [[ -n "${INFRA_ISSUE_URL:-}" ]]; then
    echo "| Infrastructure tracking issue | ${INFRA_ISSUE_URL} (scan, plan, apply and verification results) |"
  fi
  echo "| Environment settings | \`${ENV_RESULT:-unknown}\` |"
  echo "| ${IDENTITY_LABEL:?} | \`${IDENTITY_RESULT:-unknown}\` |"
  if [[ "${REPO_EXISTED:-}" == "false" ]]; then
    local ci_note=""
    if [[ "${CI_RETRIED:-}" == "true" ]]; then ci_note=" · rerun once by the platform"; fi
    echo "| CI + dev deploy (app repo) | ${ci_cell}${CI_RUN_ID:+ (run #${CI_RUN_ID})}${ci_note} |"
  fi
  echo
  if [[ "$RESULT" == "success" ]]; then
    echo "$closing"
  else
    # CI failures are the application team's to fix; keep that guidance.
    if [[ -n "$closing" && "${CI_CONCLUSION:-success}" != "success" ]]; then
      echo "$closing"
      echo
    fi
    stage_table
  fi
  echo
  next_step
  access_blocks
}

# ── report ──────────────────────────────────────────────────────────────────
report() {
  local outcome
  case "$RESULT" in
    success)   outcome="run succeeded" ;;
    cancelled) outcome="run cancelled" ;;
    unknown)   outcome="run result unknown" ;;
    *)         outcome="run failed" ;;
  esac
  echo "## Provision Infrastructure (${CLOUD}) — ${outcome}"
  echo
  banner
  echo "| | |"
  echo "|---|---|"
  echo "| Provisioning run | [#${RUN_ID}](${RUN_URL}) |"
  echo "| Result | \`${RESULT}\` |"
  if [[ -n "$FIRST_FAILED" ]]; then
    echo "| First stage that did not succeed | ${FIRST_FAILED} |"
  fi
  if [[ -n "${APP_ISSUE_URL:-}" ]];   then echo "| App repo issue   | ${APP_ISSUE_URL} |";   fi
  if [[ -n "${INFRA_ISSUE_URL:-}" ]]; then echo "| Infra repo issue | ${INFRA_ISSUE_URL} |"; fi
  if [[ "${CI_RETRIED:-}" == "true" ]]; then
    echo "| First CI run | rerun once: GitHub rejected the first attempt at set-up because the allowed-actions policy had not yet applied to the new repository |"
  fi
  echo
  stage_table
  access_blocks
}

case "$MODE" in
  infra-comment) infra_comment ;;
  app-comment)   app_comment ;;
  report)        report ;;
esac
