#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"

packages=(IMCore IMClientKit IMServer)
if [[ $# -eq 1 && "$1" == "--server-packages" ]]; then
  packages=(IMCore IMServer)
elif [[ $# -ne 0 ]]; then
  printf 'Usage: %s [--server-packages]\n' "${0##*/}" >&2
  exit 2
fi

python3 "${repo_root}/scripts/check_swift_vendors.py"
python3 "${repo_root}/scripts/check_server_boundaries.py"
python3 "${repo_root}/scripts/check_actor_serialization_boundaries.py"
python3 "${repo_root}/scripts/check_virtual_actor_inventory.py"
python3 "${repo_root}/IMServer/Protocol/generate_actor_rpc.py" --check
python3 "${repo_root}/scripts/test_protocol_documentation.py"

for package in "${packages[@]}"; do
  # Let the selected Swift toolchain run Swift Testing itself. Invoking
  # Xcode's xctest directly loses the selected toolchain's libTesting.dylib.
  test_args=(--disable-automatic-resolution --package-path "${repo_root}/${package}")
  if [[ "${package}" != "IMCore" ]]; then
    # ClientKit has shared timing windows, and Server's database suites install
    # and drop one schema. Preserve those contracts by running tests serially.
    test_args+=(--no-parallel)
  fi
  swift test "${test_args[@]}"
done

# A small real-process TLS check covers the custom Actor transport without a DB.
swift build --disable-automatic-resolution --package-path "${repo_root}/IMServer" --product IMActorRuntimeProbe
actor_probe_bin="$(swift build --disable-automatic-resolution --package-path "${repo_root}/IMServer" --show-bin-path)"
python3 "${repo_root}/IMServer/Tests/IMActorRuntimeProbe/run-smoke.py" "${actor_probe_bin}/IMActorRuntimeProbe"

# Keep generated protocol code, clean PostgreSQL bootstrap, startup schema
# coverage and strict deployment examples in the same required gate as the
# code they describe. A green unit suite must not permit deployment drift.
bash "${repo_root}/scripts/check_protobuf_generated.sh"
bash "${repo_root}/scripts/check_actor_protobuf_generated.sh"
bash "${repo_root}/IM/scripts/test_local_environment_contract.sh"
bash "${repo_root}/scripts/check_schema_readiness_tables.sh"
if [[ "${IM_SCHEMA_BOOTSTRAP_COVERED_BY_POSTGRES_INTEGRATION:-0}" == "1" ]]; then
  printf '%s\n' 'Standalone Docker bootstrap/drift drill skipped; the provisioned integration gate installs the canonical schema.'
else
  bash "${repo_root}/scripts/test_postgres_schema_bootstrap.sh"
fi
bash "${repo_root}/scripts/check_runtime_env_examples.sh"
bash "${repo_root}/scripts/check_document_links.sh"
bash "${repo_root}/scripts/check_document_structure.sh"
