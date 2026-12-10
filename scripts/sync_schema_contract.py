#!/usr/bin/env python3
"""Synchronize generated PostgreSQL schema contract artifacts from single sources.

Single sources of truth:
  - IM/sql/schema.sql           (canonical schema_id, relations, function prosrc SHA-256)
  - IM/sql/schema_contract.sql  (named -- @check <tag> SQL predicates)

Generated outputs:
  - IMServer/Sources/IMServerInfrastructure/SchemaContractChecks.generated.swift
  - IM/scripts/current_schema_contract.sql

Usage:
  python3 scripts/sync_schema_contract.py          # regenerate both files
  python3 scripts/sync_schema_contract.py --check  # verify both files are up to date
"""
from __future__ import annotations

import argparse
import hashlib
import pathlib
import re
import sys


def parse_schema(schema_text: str) -> tuple[str, list[str], dict[str, str]]:
    schema_ids = sorted(set(re.findall(r"im-current-(\d+)", schema_text)))
    if len(schema_ids) != 1:
        raise ValueError(f"schema.sql must declare exactly one im-current-<N> ID, found {schema_ids!r}")
    schema_id = f"im-current-{schema_ids[0]}"

    relations = sorted(
        set(
            re.findall(
                r"CREATE\s+(?:UNLOGGED\s+)?(?:TABLE|VIEW|MATERIALIZED\s+VIEW)\s+(?:IF\s+NOT\s+EXISTS\s+)?im\.([a-z0-9_]+)",
                schema_text,
            )
        )
    )
    if "schema_contract" in relations:
        relations.remove("schema_contract")
        relations.insert(0, "schema_contract")
    if not relations:
        raise ValueError("no im.* relations found in IM/sql/schema.sql")

    fn_hashes: dict[str, str] = {}
    fn_pat = re.compile(
        r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+im\.([a-z0-9_]+)\([^)]*\).*?AS\s+(\$[A-Za-z0-9_]*\$)(.*?)\2;",
        re.S,
    )
    for m in fn_pat.finditer(schema_text):
        fn_name, body = m.group(1), m.group(3)
        fn_hashes[fn_name] = hashlib.sha256(body.encode("utf-8")).hexdigest()

    return schema_id, relations, fn_hashes


def parse_contract_checks(contract_text: str) -> list[tuple[str, str]]:
    checks: list[tuple[str, str]] = []
    current_tag: str | None = None
    current_lines: list[str] = []

    for line in contract_text.splitlines():
        if line.startswith("-- @check "):
            if current_tag is not None:
                sql = "\n".join(current_lines).strip()
                if not sql:
                    raise ValueError(f"empty SQL body for @check {current_tag}")
                checks.append((current_tag, sql))
            current_tag = line[len("-- @check ") :].strip()
            current_lines = []
        elif current_tag is not None:
            current_lines.append(line)

    if current_tag is not None:
        sql = "\n".join(current_lines).strip()
        if not sql:
            raise ValueError(f"empty SQL body for @check {current_tag}")
        checks.append((current_tag, sql))

    if not checks:
        raise ValueError("no -- @check entries found in IM/sql/schema_contract.sql")
    return checks


def resolve_static_placeholders(
    text: str, schema_id: str, fn_hashes: dict[str, str], label: str
) -> str:
    result = text.replace("{{schema_id}}", schema_id)

    def repl_hash(m: re.Match[str]) -> str:
        fn_name = m.group(1)
        if fn_name not in fn_hashes:
            raise ValueError(f"{label}: unknown function in placeholder {{{{sha256:{fn_name}}}}}")
        return fn_hashes[fn_name]

    result = re.sub(r"\{\{sha256:([a-z0-9_]+)\}\}", repl_hash, result)
    unknown = [
        p
        for p in re.findall(r"\{\{[^}]+\}\}", result)
        if p not in ("{{schema}}", "{{housekeeping_rotation_period}}")
    ]
    if unknown:
        raise ValueError(f"{label}: unresolved placeholders {unknown!r}")
    return result


def render_swift(
    schema_id: str, relations: list[str], checks: list[tuple[str, str]], fn_hashes: dict[str, str]
) -> str:
    lines: list[str] = [
        "// GENERATED FILE — DO NOT EDIT DIRECTLY.",
        "// Source: IM/sql/schema.sql + IM/sql/schema_contract.sql",
        "// Regenerate with: python3 scripts/sync_schema_contract.py",
        "",
        "struct SchemaContractCheck: Sendable {",
        "    let tag: String",
        "    let sqlTemplate: String",
        "}",
        "",
        "enum SchemaContractChecks {",
        f'    static let currentSchemaID = "{schema_id}"',
        "    static let requiredTables: [String] = [",
    ]
    for i in range(0, len(relations), 6):
        chunk = ", ".join(f'"{r}"' for r in relations[i : i + 6])
        lines.append(f"        {chunk},")
    lines.append("    ]")
    lines.append("")
    lines.append("    static let checks: [SchemaContractCheck] = [")
    for raw_tag, raw_sql in checks:
        tag = resolve_static_placeholders(raw_tag, schema_id, fn_hashes, f"tag:{raw_tag}")
        sql = resolve_static_placeholders(raw_sql, schema_id, fn_hashes, f"check:{tag}")
        if '"""#' in sql:
            raise ValueError(f"check {tag}: SQL contains Swift raw string delimiter")
        if not re.search(r"\bAS\s+ok\b", sql):
            raise ValueError(f"check {tag}: SQL must alias its boolean output column 'AS ok'")
        lines.append("        .init(")
        lines.append(f'            tag: "{tag}",')
        lines.append('            sqlTemplate: #"""')
        for sql_line in sql.splitlines():
            lines.append(f"                {sql_line}")
        lines.append('                """#')
        lines.append("        ),")
    lines.append("    ]")
    lines.append("}")
    lines.append("")
    return "\n".join(lines)


def parse_optional_relations(root: pathlib.Path | None = None) -> list[str]:
    base = root if root is not None else pathlib.Path(__file__).resolve().parents[1]
    journal_path = base / "IM/sql/realtime-change-journal.sql"
    if not journal_path.exists():
        return []
    return re.findall(
        r"CREATE\s+TABLE(?:\s+IF\s+NOT\s+EXISTS)?\s+im\.([a-z0-9_]+)\b",
        journal_path.read_text(),
        flags=re.IGNORECASE,
    )


def render_shell_contract(
    schema_id: str,
    relations: list[str],
    checks: list[tuple[str, str]],
    fn_hashes: dict[str, str],
    optional_relations: list[str] | None = None,
) -> str:
    resolved_optional = parse_optional_relations() if optional_relations is None else optional_relations
    rel_array = ", ".join(f"'{r}'" for r in relations)
    allowed_relations = list(dict.fromkeys([*relations, *resolved_optional]))
    allowed_array = ", ".join(f"'{r}'" for r in allowed_relations)
    check_blocks: list[str] = []
    for raw_tag, raw_sql in checks:
        tag = resolve_static_placeholders(raw_tag, schema_id, fn_hashes, f"tag:{raw_tag}")
        sql = resolve_static_placeholders(raw_sql, schema_id, fn_hashes, f"check:{tag}")
        sql = sql.replace("{{schema}}", "im").replace("{{housekeeping_rotation_period}}", "9223372036854775807")
        if "$im_schema_contract$" in sql:
            raise ValueError(f"check {tag}: SQL contains dollar-quote delimiter")
        indented = "\n".join(f"            {l}" for l in sql.splitlines())
        check_blocks.append(f"        -- @check {tag}\n        (\n{indented}\n        )")

    inner_query = "    SELECT (\n" + "\n        AND\n".join(check_blocks) + "\n    ) AS ok"
    lines: list[str] = [
        "-- GENERATED FILE — DO NOT EDIT DIRECTLY.",
        "-- Source: IM/sql/schema.sql + IM/sql/schema_contract.sql",
        "-- Regenerate with: python3 scripts/sync_schema_contract.py",
        "--",
        "-- pg_get_constraintdef and pg_get_indexdef qualify im objects according to",
        "-- the caller's search_path. Evaluate the contract in a private empty path so",
        "-- the exact DDL checks work from psql, Compose, and application sessions alike.",
        "WITH schema_visibility AS MATERIALIZED (",
        "    SELECT pg_catalog.set_config('search_path', '', true) AS active_path",
        ")",
        "SELECT CASE",
        "    WHEN NOT (",
        "        -- All canonical relations from IM/sql/schema.sql must exist in im.",
        f"        NOT EXISTS (SELECT 1 FROM unnest(ARRAY[{rel_array}]) AS required(name) WHERE to_regclass('im.' || required.name) IS NULL)",
        "        AND",
        "        -- No unexpected/retired tables or views may exist in im.",
        f"        NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'im' AND c.relkind IN ('r','p','v','m') AND NOT (c.relname = ANY(ARRAY[{allowed_array}])))",
        "    ) THEN false",
        "    ELSE pg_catalog.query_to_xml($im_schema_contract$",
        inner_query,
        "    $im_schema_contract$, true, true, '')::text LIKE '%<ok>true</ok>%'",
        "END FROM schema_visibility;",
        "",
    ]
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify generated files match sources")
    args = parser.parse_args()

    root = pathlib.Path(__file__).resolve().parents[1]
    schema_text = (root / "IM/sql/schema.sql").read_text()
    journal_text = (root / "IM/sql/realtime-change-journal.sql").read_text()
    contract_text = (root / "IM/sql/schema_contract.sql").read_text()

    schema_id, relations, fn_hashes = parse_schema(schema_text)
    optional_relations = parse_optional_relations(root)
    checks = parse_contract_checks(contract_text)

    targets = [
        (
            root / "IMServer/Sources/IMServerInfrastructure/SchemaContractChecks.generated.swift",
            render_swift(schema_id, relations, checks, fn_hashes),
        ),
        (
            root / "IM/scripts/current_schema_contract.sql",
            render_shell_contract(schema_id, relations, checks, fn_hashes, optional_relations=optional_relations),
        ),
    ]

    if args.check:
        stale = []
        for path, expected in targets:
            actual = path.read_text() if path.exists() else None
            if actual != expected:
                stale.append(str(path.relative_to(root)))
        if stale:
            print(
                "Schema contract artifacts are out of sync with IM/sql/schema.sql and IM/sql/schema_contract.sql:\n"
                + "\n".join(f"  - {p}" for p in stale)
                + "\nRun: python3 scripts/sync_schema_contract.py",
                file=sys.stderr,
            )
            return 1
        print(
            f"schema contract artifacts are in sync ({schema_id}, {len(relations)} relations, {len(checks)} checks)."
        )
        return 0

    for path, content in targets:
        path.write_text(content)
    print(
        f"Synchronized {len(targets)} schema contract artifacts ({schema_id}, {len(relations)} relations, {len(checks)} checks)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
