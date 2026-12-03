"""Explain scheduling delay on the serial connections of the direct PostgreSQL writer."""

import argparse
import csv
import json
import math
import re
from pathlib import Path

from summarize_v2_pg_checkpoint_windows import SECOND, WINDOW, summarize


def analyze(stage: Path, ordinal: int) -> dict:
    windows = summarize(stage)["windows"]
    if not 1 <= ordinal <= len(windows):
        raise ValueError(f"run has {len(windows)} complete checkpoint windows")
    window = windows[ordinal - 1]
    result = json.loads((stage / "result.json").read_text())
    traces = stage / f"rate-{result['targetMessagesPerSecond']}"
    warmup = int(re.search(r"warmupSeconds=(\d+)", (traces / "run.log").read_text())[1])
    start = warmup * SECOND + round(window["startSeconds"] * SECOND)
    with (traces / "transactions.csv").open() as stream:
        batches = sorted(csv.DictReader(stream), key=lambda row: int(row["slot"]))

    previous = {}
    cohort = []
    intervals = []
    for batch in batches:
        connection, slot, scheduled, sent, done, committed = (
            int(batch[k]) for k in ("connection", "slot", "scheduled_us", "sent_us", "done_us", "committed")
        )
        prior_slot, prior_done = previous.get(connection, (None, 0))
        if prior_done > sent:
            raise ValueError(f"connection {connection} had concurrent writes at slot {slot}")
        previous[connection] = (slot, done)
        if done > start:
            intervals.append((sent, done))
        if committed and start <= scheduled < start + WINDOW:
            lag = sent - scheduled
            busy = max(0, prior_done - scheduled)
            cohort.append(dict(connection=connection, slot=slot, priorSlot=prior_slot, scheduledUs=scheduled,
                               scheduledToSendUs=lag, occupiedByPriorWorkUs=busy,
                               remainingUs=lag - busy, sendToCommitUs=done - sent,
                               scheduledToCommitUs=done - scheduled,
                               phasesUs={key.removesuffix("_us"): int(batch[key]) for key in
                                         ("packet_us", "begin_us", "fence_us", "body_us", "receipt_us", "commit_us")
                                         if batch.get(key)}))

    if not cohort:
        raise ValueError("no committed batches in window")
    rank = math.ceil(len(cohort) * .99) - 1
    commit_sample = sorted(cohort, key=lambda row: row["scheduledToCommitUs"])[rank]
    sample = sorted(cohort, key=lambda row: row["scheduledToSendUs"])[rank]
    tail = [row for row in cohort if row["scheduledToSendUs"] >= sample["scheduledToSendUs"]]
    total_lag = sum(row["scheduledToSendUs"] for row in tail)
    busy = sum(row["occupiedByPriorWorkUs"] for row in tail)
    # Count concurrent transactions over each tail batch's own waiting interval.
    end = max(row["scheduledUs"] + row["scheduledToSendUs"] for row in tail)
    intervals = [(sent, done) for sent, done in intervals if sent < end]
    pool_time = 0
    for row in tail:
        left = row["scheduledUs"]
        right = left + row["scheduledToSendUs"]
        pool_time += sum(max(0, min(right, done) - max(left, sent)) for sent, done in intervals)
    return dict(checkpoint=ordinal, window=window, scheduleLagP99Batch=sample, scheduledToCommitP99Batch=commit_sample,
                tailBatchCount=len(tail), priorWorkPercentOfTailLag=round(100 * busy / total_lag, 3) if total_lag else None,
                connectionsObserved=len(previous),
                meanInFlightDuringTailWait=round(pool_time / total_lag, 3) if total_lag else None)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", type=Path, help="direct benchmark stage containing result.json")
    parser.add_argument("--checkpoint", type=int, required=True, help="one-based checkpoint ordinal")
    args = parser.parse_args()
    print(json.dumps(analyze(args.stage, args.checkpoint), indent=2))
