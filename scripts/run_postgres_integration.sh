#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"
compose_file="${repo_root}/IM/docker-compose.integration.yml"
project_name="imintegration"

cleanup() {
  docker compose --project-name "${project_name}" --file "${compose_file}" down --volumes --remove-orphans
}
trap cleanup EXIT

docker compose --project-name "${project_name}" --file "${compose_file}" up --detach --wait
IM_POSTGRES_TEST_DATABASE_URL='postgres://im_test:im_test@127.0.0.1:55432/im_test' \
IM_POSTGRES_TEST_SECONDARY_DATABASE_URL='postgres://im_test:im_test@127.0.0.1:55433/im_test' \
IM_POSTGRES_TEST_CONTROL_DATABASE_URL='postgres://im_test:im_test@127.0.0.1:55434/im_test' \
IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE=1 \
IM_REQUIRE_CROSS_STORE_POSTGRES_TESTS=1 \
swift test --disable-automatic-resolution --no-parallel --package-path "${repo_root}/IMServer"
