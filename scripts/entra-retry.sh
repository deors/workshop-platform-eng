#!/usr/bin/env bash
# entra-retry.sh — sourced helper that retries an Azure CLI call while
# Microsoft Entra ID refuses it with its concurrent-requests error, which it
# returns when several jobs write to the same application object at once.
# Any other error is returned at once.
#
# Usage:
#   source scripts/entra-retry.sh
#   OUT=$(entra_retry az ad app federated-credential list --id "$APP_ID" -o json)
#
# The command's stdout is passed through on success; its stderr always reaches
# the log. Returns the command's exit status.
#
# Tunables via environment:
#   ENTRA_RETRY_ATTEMPTS  total attempts                       (default 5)
#   ENTRA_RETRY_DELAY     base delay in seconds; doubles each
#                         retry, plus up to that much random
#                         jitter so parallel jobs spread out   (default 5)

entra_retry() {
  local attempts="${ENTRA_RETRY_ATTEMPTS:-5}"
  local delay="${ENTRA_RETRY_DELAY:-5}"
  local out err rc attempt wait
  out=$(mktemp)
  err=$(mktemp)
  for ((attempt = 1; ; attempt++)); do
    rc=0
    "$@" >"$out" 2>"$err" || rc=$?
    cat "$err" >&2
    if [[ $rc -eq 0 ]]; then
      cat "$out"
      break
    fi
    if (( attempt >= attempts )) || ! grep -qi 'concurrent requests' "$err"; then
      break
    fi
    wait=$(( delay * (1 << (attempt - 1)) + (delay > 0 ? RANDOM % (delay + 1) : 0) ))
    echo "::warning::Entra ID concurrent-requests error (attempt ${attempt}/${attempts}) on '${*:1:5}'; retrying in ${wait}s" >&2
    sleep "$wait"
  done
  rm -f "$out" "$err"
  return "$rc"
}
