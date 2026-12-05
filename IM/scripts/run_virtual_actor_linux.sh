#!/usr/bin/env bash
set -Eeuo pipefail

# Host-side entry point. All Swift artifacts live in Compose-owned /tmp volumes;
# the repository is mounted read-only by docker-compose.isolated-tests.yml.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/../.." && pwd)"
project="${IM_VA_LINUX_COMPOSE_PROJECT:-im-va-v1-linux}"
docker_cli=(docker)
if [[ -n "${DOCKER_CONTEXT:-}" ]]; then
  docker_cli+=(--context "$DOCKER_CONTEXT")
fi
case "$project" in
  im-va-*) ;;
  *) printf 'IM_VA_LINUX_COMPOSE_PROJECT must begin im-va-: %s\n' "$project" >&2; exit 64 ;;
esac
compose=("${docker_cli[@]}" compose -p "$project" -f "$repo_root/IM/docker-compose.isolated-tests.yml")
if [[ -n "${IM_VA_LINUX_CACHE_DIR:-}" || -n "${IM_VA_LINUX_SCRATCH_DIR:-}" ]]; then
  [[ -n "${IM_VA_LINUX_CACHE_DIR:-}" && -n "${IM_VA_LINUX_SCRATCH_DIR:-}" ]] || {
    printf 'set both IM_VA_LINUX_CACHE_DIR and IM_VA_LINUX_SCRATCH_DIR\n' >&2; exit 64;
  }
  python3 "$script_dir/virtual_actor_bind_paths.py" \
    "$repo_root" "$IM_VA_LINUX_CACHE_DIR" "$IM_VA_LINUX_SCRATCH_DIR"
  mkdir -p "$IM_VA_LINUX_CACHE_DIR" "$IM_VA_LINUX_SCRATCH_DIR"
  export IM_VA_LINUX_CACHE_DIR IM_VA_LINUX_SCRATCH_DIR
  compose+=(-f "$repo_root/IM/docker-compose.virtual-actor-linux-bind.yml")
fi

usage() {
  printf 'usage: %s build [release-product ...] | test <IMCore|IMServer> <filter-regex>\n' "$0" >&2
  exit 64
}

action="${1:-}"
case "$action" in
  build)
    shift
    if (( $# == 0 )); then
      set -- IMAccountServerApp IMOperatorServerApp IMServerApp IMLocalGatewayProbe IMGatewayLoadGenerator
    fi
    for product in "$@"; do
      [[ "$product" =~ ^[A-Za-z][A-Za-z0-9]*$ ]] || usage
    done
    "${compose[@]}" \
      run --build --rm --no-deps --entrypoint bash swift-tests \
      /workspace/IM/scripts/virtual_actor_linux_runner.sh build "$@"
    ;;
  test)
    (( $# == 3 )) || usage
    [[ "$2" == IMCore || "$2" == IMServer ]] || usage
    [[ -n "$3" ]] || usage
    "${compose[@]}" \
      run --build --rm --entrypoint bash swift-tests \
      /workspace/IM/scripts/virtual_actor_linux_runner.sh test "$2" "$3"
    ;;
  *) usage ;;
esac
