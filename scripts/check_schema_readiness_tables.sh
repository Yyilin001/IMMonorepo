#!/usr/bin/env bash
set -Eeuo pipefail

# The shared gateway/account/operator startup gate must fail before traffic if
# any required relation from the clean schema is absent. Keep this check independent of
# a live database so a canonical schema edit cannot silently escape
# `SchemaReadiness.requiredTables`.

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sql_dir="${root_dir}/IM/sql"
readiness_source="${root_dir}/IMServer/Sources/IMServerInfrastructure/SchemaContractChecks.generated.swift"

sql_relations() {
  sed -nE 's/^[[:space:]]*CREATE (UNLOGGED )?(TABLE|VIEW) (IF NOT EXISTS )?im\.([a-z0-9_]+).*/\4/p' \
    "${sql_dir}/schema.sql" | sort -u
}

readiness_tables() {
  sed -n '/requiredTables: \[String\] = \[/,/^    \]/p' "${readiness_source}" \
    | grep -Eo '"[a-z0-9_]+"' \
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
