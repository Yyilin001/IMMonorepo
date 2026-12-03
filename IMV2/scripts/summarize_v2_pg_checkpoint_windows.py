"""Report scheduled-to-commit latency for each checkpoint in a direct PG write run."""

from __future__ import annotations

import argparse
import csv
import json
import math
import re
from datetime import datetime, timedelta, timezone
from pathlib import Path


SECOND = 1_000_000
WINDOW = 4 * SECOND


def p99_ms(values):
    values = sorted(values)
    return values[math.ceil(len(values) * .99) - 1] / 1000 if values else None


def summarize(stage: Path, duration_seconds: int | None = None) -> dict:
    result = json.loads((stage / "result.json").read_text())
    batch = result["batchMessages"]
    rate = result["targetMessagesPerSecond"]
    traces = stage / f"rate-{rate}"
    meta = (traces / "run.log").read_text()
    origin = int(re.search(r"startUnixMicros=(\d+)", meta)[1])
    begin = int(re.search(r"warmupSeconds=(\d+)", meta)[1]) * SECOND
    duration = int(re.search(r"actualDurationSeconds=(\d+)", meta)[1])
    if duration_seconds is not None and not 0 < duration_seconds <= duration:
        raise ValueError("requested interval exceeds the measured duration")
    interval = duration_seconds or duration
    end = begin + interval * SECOND
    run_complete = (duration == int(re.search(r"\bdurationSeconds=(\d+)", meta)[1])
                    and result["scheduledCommittedBatches"] == result["scheduledBatches"]
                    and result["sqlErrorsIncludingWarmup"] == 0)

    latencies = {}
    confirmed = 0
    with (traces / "transactions.csv").open() as stream:
        for row in csv.DictReader(stream):
            slot = int(row["slot"])
            scheduled = int(row["scheduled_us"])
            if scheduled != slot * batch * SECOND // rate or slot in latencies:
                raise ValueError(f"invalid schedule for slot {slot}")
            sent = int(row["sent_us"])
            done = int(row["done_us"])
            if not scheduled <= sent <= done:
                raise ValueError(f"invalid timestamps for slot {slot}")
            committed = int(row["committed"])
            latencies[slot] = (done - scheduled, sent - scheduled, done - sent) if committed else None
            if committed and begin <= done < end:
                confirmed += batch

    windows = []
    partial_windows = []
    epoch = datetime(1970, 1, 1, tzinfo=timezone.utc)

    def first_slot(at_us):
        return (at_us * rate + batch * SECOND - 1) // (batch * SECOND)

    for line in (stage / "postgres.log").read_text().splitlines():
        match = re.match(r"^(\S+ \S+) UTC \[\d+\] LOG:\s+checkpoint starting: (.+)", line)
        if not match:
            continue
        timestamp = datetime.fromisoformat(match[1]).replace(tzinfo=timezone.utc)
        start = (timestamp - epoch) // timedelta(microseconds=1) - origin
        if not begin <= start < end:
            continue
        offset = (start - begin) / SECOND
        if start + WINDOW > end:
            partial_windows.append(offset)
            continue
        # Include slots by original schedule, even when they start or finish after the window.
        first = first_slot(start)
        stop = first_slot(start + WINDOW)
        observed = [latencies.get(slot) for slot in range(first, stop)]
        committed = [value for value in observed if value is not None]
        p99 = p99_ms(total for total, lag, sql in committed)
        windows.append(dict(startSeconds=offset, reason=match[2], scheduled=stop - first,
                            committed=len(committed), p99Ms=p99,
                            scheduleLagP99Ms=p99_ms(lag for total, lag, sql in committed),
                            sqlToCommitP99Ms=p99_ms(sql for total, lag, sql in committed),
                            within100ms=len(committed) == stop - first and p99 is not None and p99 <= 100))
    last_slot = min(first_slot(end), (begin + duration * SECOND) * rate // (batch * SECOND))
    cohort = [latencies.get(slot) for slot in range(first_slot(begin), last_slot)]
    run_complete = run_complete and all(sample is not None for sample in cohort)
    return dict(runComplete=run_complete, seconds=interval, confirmedMessages=confirmed,
                messagesPerSecond=round(confirmed / interval, 2),
                plannedToCommitP99Ms=p99_ms(sample[0] for sample in cohort if sample is not None),
                windows=windows, partialWindowStarts=partial_windows,
                allWithin100ms=run_complete and bool(windows) and not partial_windows
                and all(w["within100ms"] for w in windows))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", type=Path, help="directory with result.json, postgres.log and rate-*/")
    parser.add_argument("--duration-seconds", type=int, help="restrict the report to the start of the measured run")
    args = parser.parse_args()
    print(json.dumps(summarize(args.stage, args.duration_seconds), indent=2))
