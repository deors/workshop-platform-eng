#!/usr/bin/env bash
# checkov-evidence.sh — evidence of one environment's Checkov scan.
#
# Reads the scan's JSON and SARIF reports and writes:
#   - SUMMARY_FILE: key=value lines (passed, failed, skipped, parsing_errors,
#     checkov_version, infra_sha), read by run-outcome.sh for the tracking
#     issue comment;
#   - GITHUB_OUTPUT: has_results, digest (SHA-256 of the SARIF report, the
#     attestation subject), name and predicate (compact JSON).
# A failed scan is evidence too: run it whatever the scan's outcome. Without a
# SARIF report there is nothing to attest and has_results is false.
#
# The predicate is published to a public transparency log: counts, versions
# and digests only, never findings or file contents.
#
# Inputs via environment:
#   CLOUD         cloud label used in the subject name: azure, aws or gcp
#   ENVIRONMENT   environment scanned
#   CONFIG_FILE   Checkov config file, relative to INFRA_DIR
#   INFRA_REPO    owner/name of the infrastructure repository
#   INFRA_DIR     its checkout, the scan's working directory (default: .)
#   RESULTS_JSON  Checkov JSON report  (default: checkov-results.json)
#   RESULTS_SARIF Checkov SARIF report (default: checkov-results.sarif)
#   SUMMARY_FILE  summary to write     (default: checkov-summary-<env>.txt)
#   GITHUB_OUTPUT step outputs file    (default: /dev/stdout)
#
# Requires: jq, yq (v4), git, sha256sum or shasum.

set -euo pipefail

: "${CLOUD:?}" "${ENVIRONMENT:?}" "${CONFIG_FILE:?}" "${INFRA_REPO:?}"
INFRA_DIR="${INFRA_DIR:-.}"
RESULTS_JSON="${RESULTS_JSON:-checkov-results.json}"
RESULTS_SARIF="${RESULTS_SARIF:-checkov-results.sarif}"
SUMMARY_FILE="${SUMMARY_FILE:-checkov-summary-${ENVIRONMENT}.txt}"
OUT="${GITHUB_OUTPUT:-/dev/stdout}"

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

if [[ ! -f "$RESULTS_SARIF" ]]; then
  echo "::warning::Checkov wrote no SARIF report for ${ENVIRONMENT}; nothing to attest."
  echo "has_results=false" >> "$OUT"
  exit 0
fi

# A single-framework scan reports one object; several frameworks report an
# array. A scan that found no resources reports the bare summary.
SUMMARY='{}'
if [[ -f "$RESULTS_JSON" ]]; then
  SUMMARY=$(jq -c '
    [ if type == "array" then .[] else . end | (.summary // .) ] as $s
    | { passed:          ([ $s[].passed         // 0 ] | add // 0),
        failed:          ([ $s[].failed         // 0 ] | add // 0),
        skipped:         ([ $s[].skipped        // 0 ] | add // 0),
        parsing_errors:  ([ $s[].parsing_errors // 0 ] | add // 0),
        checkov_version: ([ $s[].checkov_version | select(. != null) ] | first // "unknown") }
  ' "$RESULTS_JSON" 2>/dev/null || echo '{}')
else
  echo "::warning::Checkov wrote no JSON report for ${ENVIRONMENT}; counts are unavailable."
fi
if [[ "$SUMMARY" == '{}' ]]; then
  SUMMARY='{"passed":null,"failed":null,"skipped":null,"parsing_errors":null,"checkov_version":"unknown"}'
fi

INFRA_SHA=$(git -C "$INFRA_DIR" rev-parse HEAD)

CONFIG_PATH="${INFRA_DIR}/${CONFIG_FILE}"
CONFIG_SHA=""
POLICIES='[]'
if [[ -f "$CONFIG_PATH" ]]; then
  CONFIG_SHA=$(sha256 "$CONFIG_PATH")
  # Custom policies: the policy files (Python or YAML) under each
  # external-checks-dir, which the config gives as a string or a list,
  # relative to the repository root.
  while IFS= read -r dir; do
    [[ -z "$dir" || ! -d "${INFRA_DIR}/${dir}" ]] && continue
    while IFS= read -r file; do
      POLICIES=$(jq -c --arg p "${file#"${INFRA_DIR}"/}" --arg d "$(sha256 "$file")" \
        '. + [{path: $p, sha256: $d}]' <<<"$POLICIES")
    done < <(find "${INFRA_DIR}/${dir}" -type f \( -name '*.py' -o -name '*.yaml' -o -name '*.yml' \) | LC_ALL=C sort)
  done < <(yq -o=json '.["external-checks-dir"] // []' "$CONFIG_PATH" \
             | jq -r 'if type == "array" then .[] else . end')
fi

PREDICATE=$(jq -nc \
  --arg env "$ENVIRONMENT" --argjson s "$SUMMARY" \
  --arg config "$CONFIG_FILE" --arg config_sha "$CONFIG_SHA" \
  --argjson policies "$POLICIES" \
  --arg repo "$INFRA_REPO" --arg sha "$INFRA_SHA" \
  '{environment: $env,
    passed: $s.passed, failed: $s.failed, skipped: $s.skipped,
    parsing_errors: $s.parsing_errors,
    checkov_version: $s.checkov_version,
    config_file: $config, config_sha256: (if $config_sha == "" then null else $config_sha end),
    custom_policies: $policies,
    infra_repo: $repo, infra_sha: $sha}')

jq -r --arg sha "$INFRA_SHA" '
  "passed=\(.passed // "")", "failed=\(.failed // "")", "skipped=\(.skipped // "")",
  "parsing_errors=\(.parsing_errors // "")", "checkov_version=\(.checkov_version)",
  "infra_sha=\($sha)"' <<<"$SUMMARY" > "$SUMMARY_FILE"

{
  echo "has_results=true"
  echo "digest=$(sha256 "$RESULTS_SARIF")"
  echo "name=checkov-results-${CLOUD}-${ENVIRONMENT}.sarif"
  echo "predicate=$PREDICATE"
} >> "$OUT"
