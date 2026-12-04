#!/usr/bin/env python3
"""Count nonblank and physical source lines in a Git revision or its worktree."""
import argparse
from collections import Counter
import io
from pathlib import Path
import subprocess
import tarfile

EXTENSIONS = set("""
.swift .c .cc .cpp .cxx .h .hh .hpp .m .mm .py .sh .bash .bat .ps1 .kt .kts
.java .dart .sql .ts .tsx .js .jsx .cs .proto .rb .html .css .modulemap
""".split())


def is_source(path):
    name = path.name
    return (path.suffix.lower() in EXTENSIONS or name in {"gradlew", "Dockerfile"}
            or (name.startswith("Dockerfile.") and not name.endswith(".dockerignore")))


def category(name):
    path = Path(name)
    if "Vendor" in path.parts:
        return "vendor"
    if "Generated" in path.parts or path.name.endswith((".pb.swift", ".g.kt", ".g.swift", ".g.dart")):
        return "generated"
    if any(part.lower() in {"test", "tests", "androidtest"} or part.endswith("Tests") for part in path.parts) or path.name.startswith("test_"):
        return "tests"
    if any(part in {"scripts", "experiments", "tools"} for part in path.parts):
        return "tools"
    return "other source"


def files(root, ref):
    def git(*args):
        return subprocess.check_output(["git", "-C", root, *args])
    if ref:
        # Git archive reads the committed blobs without switching branches.
        with tarfile.open(fileobj=io.BytesIO(git("archive", "--format=tar", ref))) as archive:
            for entry in archive:
                if entry.isfile() and is_source(Path(entry.name)):
                    yield entry.name, archive.extractfile(entry).read()
    else:
        for item in git("ls-files", "--cached", "--others", "--exclude-standard", "-z").split(b"\0"):
            if item:
                name = item.decode()
                p = root / name
                if is_source(p) and not p.is_symlink() and p.is_file():
                    yield name, p.read_bytes()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", help="Git commit or tag (default: working tree)")
    parser.add_argument("--breakdown", action="store_true", help="show separate source categories")
    args = parser.parse_args()
    root = Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip())
    totals = Counter()
    groups = {}
    for name, data in files(root, args.ref):
        lines = data.splitlines()
        counts = dict(files=1, physical=len(lines), nonblank=sum(bool(s.strip()) for s in lines))
        totals.update(counts)
        if args.breakdown:
            groups.setdefault(category(name), Counter()).update(counts)
    for group, count in sorted(groups.items()):
        print(f"{group:<13} {count['nonblank']:>8} nonblank")
    print(f"{args.ref or 'worktree'}  files={totals['files']}  physical={totals['physical']}  nonblank={totals['nonblank']}")


if __name__ == "__main__":
    main()
