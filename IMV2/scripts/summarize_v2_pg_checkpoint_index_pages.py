#!/usr/bin/env python3
"""Count distinct index blocks in a retained PostgreSQL 16 checkpoint WAL slice."""
import argparse
import json
import os
import re
import subprocess
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

INDEXES = (
    "im_v2.message_send_completions_pkey",
    "im_v2.messages_latest_visible_idx",
    "im_v2.messages_room_timeline_sequence_key",
)
PK = INDEXES[0]
TX = re.compile(rb"tx:\s*(\d+),")
COMMIT = re.compile(rb"desc: COMMIT ([\d-]+ [\d:.]+) UTC")
LSN = re.compile(rb"lsn: ([\dA-F]+/[\dA-F]+),")
BLOCK = re.compile(rb"rel (\d+)/(\d+)/(\d+) fork main blk (\d+)")
IMAGE = re.compile(rb"hole: offset: \d+, length: (\d+)")
SAVED = re.compile(rb"compression saved: (\d+)")
BLOCK_SIZE = 8192  # verified against pg_walinspect image byte totals below


class Counts:
    def __init__(self):
        self.pages = set()
        self.imaged_pages = set()
        self.images = self.image_bytes = 0

    def visit(self, page, image_bytes):
        self.pages.add(page)
        if image_bytes is not None:
            self.imaged_pages.add(page)
            self.images += 1
            self.image_bytes += image_bytes

    def summary(self):
        return dict(distinctReferencedBlocks=len(self.pages), distinctImagedBlocks=len(self.imaged_pages),
                    images=self.images, imageBytes=self.image_bytes)


def lsn_value(text):
    high, low = text.split("/")
    return (int(high, 16) << 32) | int(low, 16)


def checkpoint_redo(archive, target):
    # Each completion line reports the redo point taken at this checkpoint's start.
    current = None
    for line in (archive / "postgres.log").read_text().splitlines():
        if "checkpoint starting:" in line:
            current = datetime.fromisoformat(line[:23]).replace(tzinfo=timezone.utc).timestamp()
        elif current == target and "checkpoint complete:" in line:
            return re.search(r"redo lsn=([\dA-F]+/[\dA-F]+)", line)[1]
    raise ValueError("missing completed checkpoint for the retained WAL")


def summarize(archive, executable, count):
    def load(name):
        return json.loads((archive / name).read_text())

    manifest = load("manifest.json")
    relation = {k.encode(): v for k, v in load("relation-map.json").items() if v in INDEXES}
    if set(relation.values()) != set(INDEXES):
        raise ValueError("incomplete index relation map")
    whole, prefix = defaultdict(Counts), defaultdict(Counts)
    redo = checkpoint_redo(archive, manifest["checkpointUnix"])
    redo_lsn = lsn_value(redo)
    if not lsn_value(manifest["low"]["lsn"]) <= redo_lsn < lsn_value(manifest["high"]["lsn"]):
        raise ValueError("redo point is outside the retained WAL")
    in_prefix = False
    prefix_end = None
    commits = matched = 0
    touched = set()
    xid = None
    cmd = [executable, "-b", "-p", str(archive / "pg_wal"), "-s", manifest["low"]["lsn"],
           "-e", manifest["high"]["lsn"]]
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, env={**os.environ, "TZ": "UTC", "LC_ALL": "C"}) as child:
        for line in child.stdout:
            if line.startswith(b"rmgr:"):
                xid = None
                if not in_prefix and matched < count:
                    in_prefix = lsn_value(LSN.search(line)[1].decode()) >= redo_lsn
                if line.startswith(b"rmgr: Btree"):
                    xid = TX.search(line)[1]
                elif line.startswith(b"rmgr: Transaction"):
                    commit = COMMIT.search(line)
                    tx = TX.search(line)[1]
                    if not commit or tx not in touched:
                        continue
                    touched.remove(tx)
                    commits += 1
                    timestamp = datetime.fromisoformat(commit[1].decode()).replace(tzinfo=timezone.utc).timestamp()
                    if in_prefix and matched < count:
                        matched += 1
                        if matched == count:
                            prefix_end = timestamp
                            in_prefix = False
                continue
            if xid is None or not line.startswith(b"\tblkref"):
                continue
            ref = BLOCK.search(line)
            if not ref or (name := relation.get(ref[3])) is None:
                continue
            if name == PK:
                touched.add(xid)
            page = (int(ref[1]), int(ref[2]), int(ref[4]))
            size = None
            if b"(FPW)" in line:
                hole, saved = IMAGE.search(line), SAVED.search(line)
                size = BLOCK_SIZE - (int(hole[1]) if hole else 0) - (int(saved[1]) if saved else 0)
            whole[name].visit(page, size)
            if in_prefix:
                prefix[name].visit(page, size)
        if child.wait():
            raise RuntimeError("pg_waldump failed")
    expected = load("fpi.json")["byRelation"]
    for name in INDEXES:
        if [whole[name].images, whole[name].image_bytes] != expected[name]:
            raise ValueError(f"image count or byte total differs from pg_walinspect for {name}")
    if matched != count:
        raise ValueError(f"only {matched} confirmed receipt-writing transactions in prefix")
    return dict(fullRangeObservedReceiptCommits=commits, fullRange={k: whole[k].summary() for k in INDEXES},
                matchedReceiptCommits=count, matchedFromRedoLSN=redo,
                matchedToMs=round((prefix_end-manifest["checkpointUnix"])*1000, 3),
                matchedRange={k: prefix[k].summary() for k in INDEXES})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--pg-waldump", default="pg_waldump")
    parser.add_argument("--commits", type=int, default=256)
    args = parser.parse_args()
    if args.commits < 1:
        parser.error("--commits must be positive")
    print(json.dumps(summarize(args.archive, args.pg_waldump, args.commits), indent=2))
