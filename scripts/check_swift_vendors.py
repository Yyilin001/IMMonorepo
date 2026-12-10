#!/usr/bin/env python3
"""Verify the reviewed Swift dependency snapshots without fetching dependencies."""

import hashlib
import json
from pathlib import Path


VENDOR = Path(__file__).resolve().parents[1] / "IMServer/Vendor"


def verify(name):
    directory = VENDOR / name
    metadata = json.loads((directory / "UPSTREAM.json").read_text())
    expected = metadata["files"]
    actual = set()
    for item in metadata["included"]:
        path = directory / item
        files = path.rglob("*") if path.is_dir() else [path]
        actual.update(str(file.relative_to(directory)) for file in files if file.is_file())
    if actual != set(expected):
        raise SystemExit(f"{name} vendor file set differs from UPSTREAM.json")
    for relative, digest in expected.items():
        if hashlib.sha256((directory / relative).read_bytes()).hexdigest() != digest:
            raise SystemExit(f"{name} vendor checksum mismatch: {relative}")
    print(f"{name} {metadata['release']} vendor checksums passed ({len(expected)} files).")


if __name__ == "__main__":
    verify("postgres-nio")
    verify("postgres-kit")
    verify("fluent-postgres-driver")
    verify("swift-http-server")
    verify("vapor")
