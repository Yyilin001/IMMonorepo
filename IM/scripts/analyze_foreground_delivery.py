#!/usr/bin/env python3
"""Join synthetic, same-host post-commit samples. Run with a prepared-pair fixture."""
import argparse
import bisect
import collections
import json
import math
from pathlib import Path


def distribution(values):
    v = sorted(values)
    def q(p):
        return round(v[math.ceil(p * len(v)) - 1] / 1000, 3) if v else None
    return dict(n=len(v), p50MS=q(.5), p95MS=q(.95), p99MS=q(.99))


def lines(path):
    with path.open() as f:
        yield from f


def analyze(run, fixture):
    d = run / 'run' / 'candidate'
    phase = [next(p for p in json.loads(f.read_text())['scenarioPhases'] if p['name'] == 'rate-10000')
             for f in d.glob('report-*.json')]
    start = max(p['startedAtUnixMilliseconds'] for p in phase) * 1000
    end = min(p['endedAtUnixMilliseconds'] for p in phase) * 1000
    members = collections.defaultdict(set)
    for line in lines(fixture):
        item = json.loads(line)
        room = item['targetRoomIDs'][0].lower()
        if room.startswith('00'):
            members[room].add(item['userID'].lower())
    rows = collections.defaultdict(lambda: collections.defaultdict(list))
    cursors = collections.defaultdict(list)
    for f in sorted((run / 'traces').glob('delivery-*.tsv')):
        for line in lines(f):
            ts, stage, room, seq, user = line.rstrip('\n').lower().split('\t')
            seq, ts = int(seq), int(ts)
            if stage == 'cursor':
                cursors[room, user].append((seq, ts))
            else:
                rows[room, seq][stage].append((ts, user, f.name))
    for v in cursors.values():
        v.sort()
    counts = collections.Counter()
    stages = collections.defaultdict(list)
    per10 = [collections.Counter() for _ in range(6)]
    rooms = set()
    for (room, seq), row in rows.items():
        if not row['commit']:
            continue
        commit, sender, _ = min(row['commit'])
        if not start <= commit < end:
            continue
        counts['committed'] += 1
        rooms.add(room)
        pair = members[room] - {sender}
        if len(pair) != 1 or sender not in members[room]:
            raise ValueError('fixture and trace identities disagree')
        peer, = pair
        b = per10[min(5, int((commit - start) // 10_000_000))]
        b['committed'] += 1
        times = {'commit': commit}
        def first(stage, check):
            return min((v for v in row[stage] if check(v)), default=None)
        if row['owner']:
            times['owner'] = min(row['owner'])[0]
        offered = first('offer', lambda v: v[1] == peer)
        if offered:
            times['offer'] = offered[0]
            ingress = first('gateway', lambda v: v[2] == offered[2] and v[0] <= offered[0])
            if ingress:
                times['gateway'] = ingress[0]
                sent = first('send', lambda v: v[1] == ingress[1] and v[0] <= ingress[0])
                if sent:
                    times['send'] = sent[0]
        arrivals = []
        for stage in ('live', 'pull'):
            v = first(stage, lambda v: v[1] == peer)
            if v:
                arrivals.append((v[0], stage))
                times[stage] = v[0]
        if arrivals:
            times['body'], source = min(arrivals)
            counts['first_' + source] += 1
            counts['peerBodyByStop' if times['body'] < end else 'peerBodyAfterStop'] += 1
            b['peerBodyByStop'] += int(times['body'] < end)
            counts['peerBodyMoreThan1sAfterStop'] += int(times['body'] >= end + 1_000_000)
        else:
            counts['missingPeerBody'] += 1
        cur = cursors.get((room, peer), [])
        i = bisect.bisect_left(cur, (seq, 0))
        if i < len(cur):
            times['cursor'] = cur[i][1]
        for a, z in [('commit','owner'),('owner','send'),('commit','send'),('send','gateway'),
                     ('commit','gateway'),('gateway','offer'),('offer','live'),('gateway','live'),
                     ('commit','live'),('commit','body'),('body','cursor'),('commit','cursor')]:
            if a in times and z in times:
                delta = times[z] - times[a]
                if delta >= 0:
                    stages[a+'To'+z.title()].append(delta)
                else:
                    counts['negative_' + a + '_' + z] += 1
    if not counts['committed']:
        raise ValueError('no post-commit trace samples in the common window')
    return dict(cohort='first post-commit observation in the common rate-10000 window',
                clock='host Unix microseconds', sampledRoomPrefix='00', sampledRooms=len(rooms),
                startUnixUS=start, endUnixUS=end, counts=counts, byCommit10s=per10,
                stages={k:distribution(v) for k,v in stages.items()})


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('run', type=Path)
    p.add_argument('fixture_credentials', type=Path)
    args = p.parse_args()
    print(json.dumps(analyze(args.run, args.fixture_credentials), indent=2, sort_keys=True))
