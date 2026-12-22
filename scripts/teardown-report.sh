#!/usr/bin/env bash
# teardown-report.sh — renders the post-destroy sweep of a single-environment
# teardown as Markdown on stdout, for the run summary and the teardown
# artifact. The cloud-specific sweep scripts (teardown-sweep-<cloud>.sh)
# produce its input; this script only formats it.
#
# Usage: teardown-report.sh <sweep.json>...
#
# Each sweep file is a JSON object; several files are concatenated in order:
#   {
#     "sections": [
#       { "title":    "what was listed",
#         "note":     "optional sentence under the title",
#         "leftover": true,     # false: listed for the record, removed afterwards
#         "error":    "",       # non-empty: the listing failed, items incomplete
#         "items": [ { "type": "...", "name": "...", "id": "...",
#                      "delete": "command that deletes it by hand" } ] }
#     ],
#     "notes": [ "what the cloud's grouping cannot see" ]
#   }
#
# Inputs via environment:
#   CLOUD, APP_NAME, ENVIRONMENT  shown in the heading
#   DESTROY_STATUS                outcome of the destroy step
#
# Outputs (GITHUB_OUTPUT, when set): leftovers (items in leftover sections),
# sweep_errors (sections whose listing failed).
#
# Requires: jq.

set -euo pipefail

: "${CLOUD:?}" "${APP_NAME:?}" "${ENVIRONMENT:?}"
[[ $# -gt 0 ]] || { echo "::error::Usage: teardown-report.sh <sweep.json>..." >&2; exit 2; }

SWEEP=$(jq -s '{ sections: (map(.sections // []) | add), notes: (map(.notes // []) | add) }' "$@")

LEFTOVERS=$(jq '[.sections[] | select(.leftover) | .items[]] | length' <<<"$SWEEP")
ERRORS=$(jq '[.sections[] | select((.error // "") != "")] | length' <<<"$SWEEP")

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  { echo "leftovers=${LEFTOVERS}"; echo "sweep_errors=${ERRORS}"; } >> "$GITHUB_OUTPUT"
fi

echo "## Teardown sweep — \`${APP_NAME}\` / \`${ENVIRONMENT}\` (${CLOUD})"
echo
echo "OpenTofu destroy: ${DESTROY_STATUS:-Unknown}"
echo
if [[ "$ERRORS" -gt 0 ]]; then
  echo "> [!WARNING]"
  echo "> **The sweep could not list everything** (${ERRORS} listing(s) failed, see below). An empty list does not prove nothing is left."
elif [[ "$LEFTOVERS" -gt 0 ]]; then
  echo "> [!WARNING]"
  echo "> **${LEFTOVERS} resource(s) of this environment are left.** Each entry below says how to delete it by hand."
else
  echo "Nothing left: the sweep found no resource of this environment."
fi
echo

jq -r '
  def cell: tostring | gsub("\\|"; "\\|") | gsub("\n"; " ");
  def code: if . == "" or . == null then "" else "`\(cell)`" end;
  .sections[]
  | "### \(.title)\n"
    + (if (.note // "") != "" then "\n\(.note)\n" else "" end)
    + (if (.error // "") != "" then "\n> [!WARNING]\n> Listing failed: \(.error | cell)\n" else "" end)
    + (if (.items | length) == 0 then
         (if (.error // "") != "" then "" else "\n_None._\n" end)
       else
         "\n| Type | Name | ID | Delete by hand |\n|---|---|---|---|\n"
         + ([ .items[] | "| \(.type | cell) | \(.name | code) | \(.id | code) | \(.delete | code) |" ] | join("\n"))
         + "\n"
       end)
' <<<"$SWEEP"

if [[ "$(jq '.notes | length' <<<"$SWEEP")" -gt 0 ]]; then
  echo "### What this sweep cannot see"
  echo
  jq -r '.notes[] | "- \(.)"' <<<"$SWEEP"
fi
