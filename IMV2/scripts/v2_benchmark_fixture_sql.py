"""Shared SQL and file helpers for isolated benchmark fixtures."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import uuid

SQL_BATCH = 500


def quoted(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def stable_uuid(namespace: uuid.UUID, label: str) -> str:
    return str(uuid.uuid5(namespace, label))


def private_write(path: Path, body: str) -> str:
    with path.open("x", encoding="utf-8") as stream:
        os.fchmod(stream.fileno(), 0o600)
        stream.write(body)
    return hashlib.sha256(body.encode()).hexdigest()


def sql_insert(table: str, columns: str, rows: list[str], *, suffix: str = "") -> str:
    return "".join(
        f"INSERT INTO im_v2.{table} ({columns}) VALUES\n  "
        + ",\n  ".join(rows[start : start + SQL_BATCH])
        + suffix
        + ";\n"
        for start in range(0, len(rows), SQL_BATCH)
    )


def guard(fixture_id: str) -> str:
    # The script deliberately has no database connection option. The SQL also
    # refuses an unmarked database, including a production DB reached by a
    # mistaken psql URL or Compose project.
    return f"""\\set ON_ERROR_STOP on
BEGIN;
DO $va_fixture_guard$
DECLARE marked boolean;
BEGIN
  IF current_database() !~ '^imv2_va_[a-z0-9_]+$'
     OR to_regclass('public.imv2_disposable_fixture_guard') IS NULL THEN
    RAISE EXCEPTION 'VA capacity fixture requires a marked disposable imv2_va_ database';
  END IF;
  EXECUTE 'SELECT EXISTS (SELECT 1 FROM public.imv2_disposable_fixture_guard WHERE fixture_id = $1)'
    INTO marked USING {quoted(fixture_id)}::uuid;
  IF NOT marked THEN
    RAISE EXCEPTION 'VA capacity fixture marker does not match this seed';
  END IF;
END
$va_fixture_guard$;
"""
