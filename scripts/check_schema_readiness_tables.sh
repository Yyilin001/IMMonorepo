#!/usr/bin/env bash
set -Eeuo pipefail

# The shared gateway/account/operator startup gate must fail before traffic if
# any required relation from the clean schema is absent. Keep this check independent of
# a live database so a canonical schema edit cannot silently escape
# `SchemaReadiness.requiredTables`.

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sql_dir="${root_dir}/IM/sql"
readiness_source="${root_dir}/IMServer/Sources/IMServerInfrastructure/SchemaReadiness.swift"

command -v rg >/dev/null 2>&1 || {
  printf 'ripgrep (rg) is required to validate schema-readiness coverage.\n' >&2
  exit 1
}

sql_relations() {
  sed -nE 's/^[[:space:]]*CREATE (TABLE|VIEW) im\.([a-z0-9_]+).*/\2/p' \
    "${sql_dir}/schema.sql" | sort -u
}

readiness_tables() {
  sed -n '/requiredTables = \[/,/^    \]/p' "${readiness_source}" \
    | rg -No '"[a-z0-9_]+"' \
    | tr -d '"' \
    | sort -u
}

missing="$(comm -23 <(sql_relations) <(readiness_tables))"
unexpected="$(comm -13 <(sql_relations) <(readiness_tables))"

if [[ -n "${missing}" || -n "${unexpected}" ]]; then
  [[ -z "${missing}" ]] || {
    printf 'schema relations missing from SchemaReadiness:\n%s\n' "${missing}" >&2
  }
  [[ -z "${unexpected}" ]] || {
    printf 'SchemaReadiness relations absent from canonical SQL schema:\n%s\n' "${unexpected}" >&2
  }
  exit 1
fi

printf 'schema readiness relation coverage check passed.\n'
