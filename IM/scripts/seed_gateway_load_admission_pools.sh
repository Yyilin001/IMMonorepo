#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$#" -ne 1 ]]; then
  printf 'usage: %s <capacity-profile-id>\n' "$0" >&2
  exit 64
fi

capacity_profile_id="$1"
[[ "${capacity_profile_id}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || {
  printf 'capacity-profile-id contains unsupported characters or is too long\n' >&2
  exit 64
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dir="$(cd "${script_dir}/.." && pwd)"
env_file="${dir}/.env.local"
compose_file="${dir}/docker-compose.local-account.yml"
compose_project="${IM_LOCAL_COMPOSE_PROJECT:-imlocalaccount}"

# shellcheck source=local_compose.sh
source "${script_dir}/local_compose.sh"

# A seed may be invoked against a retained source database independently of
# fresh Compose initialization. Install only this repeatable extension first.
"${script_dir}/install_realtime_journal.sh" --print-sql |
  local_compose "${env_file}" --project-name "${compose_project}" --file "${compose_file}" \
    exec -T postgres psql -X --set=ON_ERROR_STOP=1 --username im --dbname im > /dev/null

printf 'gateway load realtime journal ready (in-memory Room Core admission active): profile=%s\n' \
  "${capacity_profile_id}"
