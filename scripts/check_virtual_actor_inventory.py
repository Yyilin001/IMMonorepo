#!/usr/bin/env python3
"""Static source/ownership sanity checks for the C0 virtual-actor inventory.

This verifies claims in the inventory, not runtime routing, authorization or
activation-fence coverage. Pass --verify-removals in a full Git checkout to verify
retirements without successors against the actual deletion commits. No database is needed.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parent.parent
INVENTORY = ROOT / "docs/reviews/virtual-actor"


def read_json(name: str) -> dict:
    return json.loads((INVENTORY / name).read_text(encoding="utf-8"))


def verify_removals(files: list[dict]) -> list[str]:
    errors = []
    by_commit: dict[str, set[str]] = {}
    for item in files:
        if "retiredPath" in item and "removedIn" in item:
            by_commit.setdefault(item["removedIn"], set()).add(item["retiredPath"])
    for commit, paths in by_commit.items():
        if not re.fullmatch(r"[0-9a-f]{40}", commit):
            errors.append(f"invalid removal commit: {commit}")
            continue
        result = subprocess.run(["git", "-C", str(ROOT), "diff-tree", "--no-renames", "--diff-filter=D",
                                 "--name-only", "--no-commit-id", "-r", commit], capture_output=True, text=True)
        if result.returncode:
            errors.append(f"deletion history unavailable: {commit}")
        else:
            errors.extend(f"not removed in {commit}: {path}" for path in sorted(paths - set(result.stdout.splitlines())))
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify-removals", action="store_true", help="verify archived paths against local Git history")
    args = parser.parse_args()
    owners = read_json("file-ownership.json")
    errors = verify_removals(owners["files"]) if args.verify_removals else []
    claims = read_json("writer-evidence.json")
    dto_index = read_json("dto-types.json")
    if owners.get("base") != claims.get("base"):
        errors.append("inventory files disagree on business base commit")

    paths: dict[str, str] = {}
    valid_owners = {"C0", "R1", "R2", "R3", "D1", "D2", "D3", "D4", "D5", "D6", "V1", "I1"}
    retired_paths: set[str] = set()
    for item in owners["files"]:
        if "retiredPath" in item:
            retired = item["retiredPath"]
            if retired in retired_paths or retired in paths:
                errors.append(f"duplicate retired owner: {retired}")
            retired_paths.add(retired)
            if (ROOT / retired).exists():
                errors.append(f"retired owned source still exists: {retired}")
            if item["owner"] not in valid_owners:
                errors.append(f"unknown retired owner: {retired}: {item['owner']}")
            if not item.get("replacedBy") and not (
                re.fullmatch(r"[0-9a-f]{40}", item.get("removedIn", "")) and item.get("retirementReason", "").strip()
            ):
                errors.append(f"retired owner lacks replacements or a documented removal: {retired}")
            continue
        path, owner = item["path"], item["owner"]
        if path in paths:
            errors.append(f"duplicate owner: {path}: {paths[path]} and {owner}")
        paths[path] = owner
        if owner not in valid_owners:
            errors.append(f"unknown owner: {path}: {owner}")
        if not (ROOT / path).is_file():
            errors.append(f"missing owned source: {path}")
    for item in owners["files"]:
        if "retiredPath" in item:
            for replacement in item.get("replacedBy", []):
                if replacement not in paths:
                    errors.append(f"retired owner replacement lacks ownership: {item['retiredPath']} -> {replacement}")
                elif not (ROOT / replacement).is_file():
                    errors.append(f"missing retired owner replacement: {replacement}")

    ledger = (INVENTORY / "writer-ledger.md").read_text(encoding="utf-8")
    catalog = (INVENTORY / "capability-catalog.md").read_text(encoding="utf-8")
    writer_ids = set(re.findall(r"^\| (W\d\d)\b", ledger, re.M))
    capability_ids = re.findall(r"^\| ((?:C|Q|K|W)\d+(?:[–-](?:C|Q|K|W)?\d+)?)\b", catalog, re.M)
    if len(capability_ids) != len(set(capability_ids)):
        errors.append("duplicate capability ID in catalog")
    claim_ids = {item["id"] for item in claims["claims"]}
    for writer_id in sorted(writer_ids ^ claim_ids):
        errors.append(f"ledger/evidence ID mismatch: {writer_id}")
    seen_claims: set[tuple[str, str, str]] = set()
    for item in claims["claims"]:
        key = item["id"], item["path"], item["symbol"]
        if key in seen_claims:
            errors.append(f"duplicate writer claim: {key}")
        seen_claims.add(key)
        path = item["path"]
        if path not in paths:
            errors.append(f"writer source lacks ownership: {path}")
        source = ROOT / path
        if not source.is_file():
            errors.append(f"missing writer source: {path}")
            continue
        text = source.read_text(encoding="utf-8")
        for field in ("symbol", "table_or_marker"):
            if item[field] not in text:
                errors.append(f"missing {field} in {path}: {item[field]}")

    signatures = "\n".join(
        line for line in catalog.splitlines() if line.startswith("- `func ")
    )
    signature_types = set(
        re.findall(r"\b[A-Z][A-Za-z0-9_]+\b", signatures)
    )
    standard_types = {"Bool", "ContinuousClock", "Data", "Date", "Instant", "Int", "Set", "String", "TimeInterval", "UInt64"}
    signature_types -= standard_types
    dto_names: set[str] = set()
    active_dto_names: set[str] = set()
    for item in dto_index["types"]:
        name, path = item["name"], item["path"]
        if name in dto_names:
            errors.append(f"duplicate DTO type: {name}")
        dto_names.add(name)
        if item.get("status") == "retired":
            if (ROOT / path).is_file() and re.search(
                rf"\b(?:struct|enum|actor|class|protocol|typealias)\s+{re.escape(name)}\b",
                (ROOT / path).read_text(encoding="utf-8"),
            ):
                errors.append(f"retired DTO still declared: {name}: {path}")
            if not item.get("replacedBy"):
                errors.append(f"retired DTO lacks replacements: {name}")
            continue
        active_dto_names.add(name)
        source = ROOT / path
        if not source.is_file():
            errors.append(f"missing DTO source: {path}")
            continue
        if source.parts[-2] != item["target"] and item["target"] not in source.parts:
            errors.append(f"DTO target mismatch: {name}: {path}")
        if not re.search(
            rf"(?m)^(?:public |internal |package |nonisolated |indirect |final )*"
            rf"(?:struct|enum|actor|class|protocol|typealias)\s+{re.escape(name)}\b",
            source.read_text(encoding="utf-8"),
        ):
            errors.append(f"missing DTO declaration: {name}: {path}")
    for item in dto_index["types"]:
        if item.get("status") == "retired":
            for replacement in item["replacedBy"]:
                if replacement not in active_dto_names:
                    errors.append(f"retired DTO replacement absent from index: {item['name']} -> {replacement}")
    # A feature removed in full has no replacement DTO. Its source deletion
    # must be recorded in the ownership manifest and its types must stay absent.
    removed_sources = {item["retiredPath"] for item in owners["files"] if "removedIn" in item}
    removed_types: set[str] = set()
    for feature in dto_index.get("removedFeatures", []):
        if feature["retiredPath"] not in removed_sources or not feature["types"]:
            errors.append(f"removed feature lacks source deletion evidence: {feature['retiredPath']}")
        for name in feature["types"]:
            if name in removed_types or name in dto_names:
                errors.append(f"duplicate removed DTO: {name}")
            removed_types.add(name)
    if removed_types:
        declarations = re.compile(
            r"\b(?:struct|enum|actor|class|protocol|typealias)\s+("
            + "|".join(re.escape(name) for name in sorted(removed_types)) + r")\b"
        )
        for root in ("IMCore/Sources", "IMServer/Sources"):
            for source in (ROOT / root).rglob("*.swift"):
                for name in declarations.findall(source.read_text(encoding="utf-8")):
                    errors.append(f"removed DTO still declared: {name}: {source.relative_to(ROOT)}")
    for name in sorted(signature_types - active_dto_names):
        errors.append(f"signature type absent from DTO index: {name}")

    if errors:
        for error in errors:
            print(f"ERROR: {error}", file=sys.stderr)
        return 1
    print(
        f"OK: {len(paths)} unique owned files, {len(writer_ids)} writer IDs, "
        f"{len(claims['claims'])} static source claims, {len(capability_ids)} catalog rows, "
        f"{len(dto_names)} indexed DTO types"
    )
    print("Static checks do not establish runtime writer coverage or fencing.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
