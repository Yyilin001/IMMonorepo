#!/usr/bin/env python3
"""Pin just the tested MediaRangeCore product of Yyilin001/HttpProxy.

The IM build uses this snapshot without credentials or proxy-only dependencies.
Run --update after testing the upstream package. --compare checks both trees.
"""
import argparse
import hashlib
from pathlib import Path

root = Path(__file__).resolve().parents[1]
snapshot = root / "IMClientKit/Vendor/MediaRangeCore"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--upstream", type=Path, default=root.parent / "HttpProxy")
actions = parser.add_mutually_exclusive_group()
actions.add_argument("--update", action="store_true")
actions.add_argument("--compare", action="store_true")
args = parser.parse_args()


def files(directory):
    paths = [Path("LICENSE")]
    for name in ("Sources/MediaRangeCore", "Tests/MediaRangeCoreTests"):
        sources = sorted((directory / name).rglob("*.swift"))
        if not sources:
            raise SystemExit(f"No Swift sources under {directory / name}")
        paths.extend(p.relative_to(directory) for p in sources)
    return {path: (directory / path).read_bytes() for path in paths}


if args.update:
    for name, data in files(args.upstream).items():
        (snapshot / name).parent.mkdir(parents=True, exist_ok=True)
        (snapshot / name).write_bytes(data)
local = files(snapshot)
if (args.update or args.compare) and local != files(args.upstream):
    raise SystemExit("The MediaRangeCore snapshot differs from upstream. Check added, removed or edited files.")
digest = "".join(f"{hashlib.sha256(data).hexdigest()}  {name.as_posix()}\n" for name, data in local.items())
pin = snapshot / "SHA256SUMS"
if args.update:
    pin.write_text(digest)
if digest != pin.read_text():
    raise SystemExit("MediaRangeCore checksum mismatch. Update the tested upstream product, then sync again.")
print("MediaRangeCore snapshot verified.")
