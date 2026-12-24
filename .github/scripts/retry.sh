# shellcheck shell=bash
# Source this file for: retry <attempts> <command> [args...]
# Runs the command until it succeeds, waiting RETRY_DELAY seconds (default 10) longer
# after each failure, and returns 1 when every attempt failed. Warnings go to stderr, so
# the command's output can be captured.
retry() {
  local attempts=$1 attempt delay
  shift
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    "$@" && return 0
    ((attempt < attempts)) || break
    delay=$((attempt * ${RETRY_DELAY:-10}))
    echo "::warning title=retry::$1 $2: attempt ${attempt}/${attempts} failed; retrying in ${delay}s" >&2
    sleep "${delay}"
  done
  return 1
}
