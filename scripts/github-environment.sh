#!/usr/bin/env bash
# github-environment.sh — sourced helper that manages a GitHub environment and
# its variables on the application repository (cloud-agnostic).
#
# Usage:
#   source scripts/github-environment.sh
#   ensure_environment
#   set_var NAME VALUE
#   remove_environment
#
# Reads from the environment:
#   REPO_FULL  application repository, owner/name
#   ENV        environment name
#   GH_TOKEN   token for gh, with admin access to REPO_FULL

# Creates the environment; succeeds when it already exists.
ensure_environment() {
  gh api -X PUT "repos/${REPO_FULL}/environments/${ENV}" --silent
}

# Updates the variable, or creates it when the update returns 404. Any other
# failure prints an ::error:: and returns non-zero.
set_var() {
  local name="$1" value="$2" err
  if err=$(gh api -X PATCH "repos/${REPO_FULL}/environments/${ENV}/variables/${name}" \
             -f "name=${name}" -f "value=${value}" --silent 2>&1); then
    return 0
  fi
  if ! grep -q "HTTP 404" <<<"$err"; then
    echo "::error::Could not update variable ${name} in environment '${ENV}': $(tr '\n' ' ' <<<"$err")"
    return 1
  fi
  gh api -X POST "repos/${REPO_FULL}/environments/${ENV}/variables" \
    -f "name=${name}" -f "value=${value}" --silent
}

# Deletes every variable of the environment, then the environment. Skips when
# the repository does not exist; deletion errors are ignored.
remove_environment() {
  local var_names var_name
  if ! gh api "repos/${REPO_FULL}" --silent 2>/dev/null; then
    echo "Application repo '${REPO_FULL}' not found. Skipping GitHub environment cleanup."
    return 0
  fi

  var_names=$(gh api "repos/${REPO_FULL}/environments/${ENV}/variables" --jq '.variables[].name' 2>/dev/null || true)
  if [[ -n "$var_names" ]]; then
    while IFS= read -r var_name; do
      [[ -z "$var_name" ]] && continue
      gh api -X DELETE "repos/${REPO_FULL}/environments/${ENV}/variables/${var_name}" --silent || true
    done <<< "$var_names"
  fi

  gh api -X DELETE "repos/${REPO_FULL}/environments/${ENV}" --silent 2>/dev/null || true
}
