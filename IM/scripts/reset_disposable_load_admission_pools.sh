#!/usr/bin/env bash
set -Eeuo pipefail

profile_id="${1:-}"

fail() {
  printf 'disposable admission reset failed: %s\n' "$1" >&2
  exit 1
}

[[ "${profile_id}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] \
  || fail 'capacity-profile-id is missing or invalid'

printf 'disposable SQL admission pools are retired; Room Core command admission is managed in memory (profile=%s)\n' \
  "${profile_id}"
