"""Summarize sampled calls started in a volatile-send phase. Output contains no identities."""
from collections import Counter, defaultdict
import json
from pathlib import Path
from summarize_v2_send_traces import (CORE_BATCH_INTERVALS, GATEWAY_BATCH_INTERVALS, percentiles, trace_rows)


def describe(values):
    return dict(samples=len(values), **percentiles(values)) if values else dict(samples=0)


def summarize(directory, *, colocated=False):
    summary = json.loads((directory/'volatile-summary.json').read_text())
    phase, = summary['phases']
    start, end = phase['startTime']*1000, phase['endTime']*1000
    stages, counts = defaultdict(list), Counter()
    gateways, cores = defaultdict(list), defaultdict(list)
    batches, calls = defaultdict(list), []
    for path in [*sorted(directory.glob('gateway-*.log')), directory/'room-core.log']:
        for row in trace_rows(path):
            seg = row['segment']
            admitted = start <= row['startedAtUnixMilliseconds'] < end
            if colocated and seg in ('gateway_rpc_batch','room_rpc_batch') and start-60_000 <= row['startedAtUnixMilliseconds'] <= end+60_000:
                key = tuple(row['operations'])
                boundary = {s['stage']:row['startedAtUnixMilliseconds']+s['startMilliseconds'] for s in row['spans']
                            if s['stage'] in ('rpc_wire_frame_written','receiver_decoded_frame_to_auth','rpc_wire_frame_enqueued','rpc_wire_terminal_received','rpc_wire_first_part_received',
                                'receiver_authentication','receiver_batch_first_room_result','receiver_result_ready')}
                (gateways if seg=='gateway_rpc_batch' else cores)[key].append((admitted,boundary))
            # A batch may start after the window while completing a call from inside it.
            if not admitted and (seg != 'gateway_rpc_batch' or not end <= row['startedAtUnixMilliseconds'] <= end+60_000):
                continue
            spans = row['spans']
            marks = defaultdict(list)
            for s in spans:
                marks[s['stage']].append(s['startMilliseconds'])
            if admitted:
                counts[seg] += 1
            def interval(label, first, last):
                if admitted and len(marks[first]) == len(marks[last]) == 1:
                    v = marks[last][0] - marks[first][0]
                    if v >= 0:
                        stages[label].append(v)
            if seg == 'gateway':
                for s in spans:
                    if s['stage'] in ('directory_resolve','result_ready_to_ack_write'):
                        stages[s['stage']].append(s['durationMilliseconds'])
                interval('gatewayDispatchToQueue', 'gateway_send_dispatch','rpc_message_batch_queued')
                interval('gatewayQueueToItemResult','rpc_message_batch_queued','rpc_message_batch_return')
                interval('itemResultToGatewayReturn','rpc_message_batch_return','gateway_send_return')
                interval('gatewayDispatchToReturn','gateway_send_dispatch','gateway_send_return')
                queued, done = marks['rpc_message_batch_queued'], marks['rpc_message_batch_return']
                if not queued:
                    counts['gatewayNoBatchQueue'] += 1
                    interval('gatewayDispatchToReturnWithoutBatchQueue','gateway_send_dispatch','gateway_send_return')
                elif len(queued) > 1:
                    counts['gatewayMultipleQueueAttempts'] += 1
                if len(queued) == len(done) == 1 and len(row['operations']) == 1:
                    base = row['startedAtProcessMilliseconds']
                    calls.append(((row['processID'],row['operations'][0]),base+queued[0],base+done[0]))
            elif seg in ('gateway_rpc_batch','room_rpc_batch'):
                pairs = GATEWAY_BATCH_INTERVALS if seg == 'gateway_rpc_batch' else CORE_BATCH_INTERVALS
                for label, first, last in pairs:
                    interval(label,first,last)
                if seg == 'gateway_rpc_batch' and admitted:
                    for span in spans:
                        if span['stage'] == 'rpc_core_window_admission':
                            stages[span['stage']].append(span['durationMilliseconds'])
                    interval('rpcLocalWrite','rpc_wire_frame_enqueued','rpc_wire_frame_written')
                if seg == 'gateway_rpc_batch' and len(marks['rpc_wire_frame_enqueued']) == 1:
                    sent = row['startedAtProcessMilliseconds'] + marks['rpc_wire_frame_enqueued'][0]
                    begin = row['startedAtProcessMilliseconds']
                    if admitted and not marks['rpc_wire_terminal_received']:
                        counts['frameEnqueuedNoTerminal'] += 1
                        if 'durationMilliseconds' in row:
                            stages['frameEnqueuedToTraceEndWithoutTerminal'].append(
                                max(0,row['durationMilliseconds']-marks['rpc_wire_frame_enqueued'][0]))
                    for op in row['operations']:
                        batches[(row['processID'],op)].append((begin,sent))
                if seg == 'room_rpc_batch' and admitted:
                    interval('groupJoinToCallerResume','receiver_batch_group_joined','receiver_batch_caller_resumed')
                    for s in spans:
                        if s['stage'] in ('receiver_authentication','receiver_batch_part_write','receiver_decoded_frame_to_auth',
                                          'receiver_frame_to_task','receiver_task_to_endpoint','receiver_endpoint_to_auth'):
                            stages[s['stage']].append(s['durationMilliseconds'])
            elif seg == 'room_actor' and admitted:
                for s in spans:
                    if s['stage'] in ('room_queue_wait','owner_worker_busy','owner_cross_room_execute','owner_ready_wait'):
                        stages[s['stage']].append(s['durationMilliseconds'])
    # Same Gateway monotonic clock and actual attempt envelope. Exclude refused
    # frames, single-item calls and ambiguous retries from this physical breakdown.
    for key,queued,done in calls:
        match = [(begin,sent) for begin,sent in batches.get(key,()) if queued <= begin <= sent <= done]
        if len(match) == 1:
            begin,sent = match[0]
            stages['gatewayQueueToBatchStart'].append(begin-queued)
            stages['batchStartToFrameEnqueued'].append(sent-begin)
            stages['frameEnqueuedToItemResult'].append(done-sent)
        else:
            counts['ambiguousBatch' if match else 'noMatchingPhysicalBatch'] += 1
    # Gauges at the last successful scrape before load, independently for each Gateway.
    gauges = {}
    with (directory/'gateway-metrics.jsonl').open() as stream:
        for line in stream:
            r = json.loads(line)
            if r['time']*1000 > start: continue
            for i,sample in enumerate(r.get('samples',[])):
                for l in (sample.get('body') or '').splitlines():
                    if l.startswith('im_v2_room_actor_cached_locations '):
                        gauges[str(i)] = int(float(l.rsplit(' ',1)[1]))
    lifecycle = defaultdict(list)
    gauges_path = directory/'room-core-metrics.jsonl'
    if gauges_path.is_file():
        for line in gauges_path.open():
            row = json.loads(line)
            if not start <= row['time']*1000 <= end: continue
            for entry in row.get('body','').splitlines():
                metric, _, count = entry.partition(' ')
                if metric in {'im_v2_room_actor_'+name for name in ('active_rooms','executing_rooms','command_rooms',
                        'idle_subscription_rooms','restoring_rooms','activation_waiters','outstanding_commands','outstanding_bytes')}:
                    lifecycle[metric.removeprefix('im_v2_room_actor_')].append(int(float(count)))
    if colocated:
        for key, entries in gateways.items():
            for inside, g in entries:
                if not inside or 'rpc_wire_frame_enqueued' not in g: continue
                terminal = 'terminal' if 'rpc_wire_terminal_received' in g else 'noTerminal'
                if len(entries)!=1 or len(cores.get(key,()))!=1:
                    counts[terminal+'MissingOrAmbiguousCore'] += 1
                    continue
                c = cores[key][0][1]
                for label, v, a, w, b in (
                    ('localWriteToCoreDecoded',g,'rpc_wire_frame_written',c,'receiver_decoded_frame_to_auth'),
                    ('frameToCore',g,'rpc_wire_frame_enqueued',c,'receiver_authentication'),
                    ('coreFirstToGatewayFirst',c,'receiver_batch_first_room_result',g,'rpc_wire_first_part_received'),
                    ('coreReadyToGatewayTerminal',c,'receiver_result_ready',g,'rpc_wire_terminal_received')):
                    if a not in v or b not in w: continue
                    elapsed = w[b] - v[a]
                    # Wall anchors are truncated to milliseconds. Do not interpret
                    # larger inversions as latency or use this on separate machines.
                    if elapsed < -2: counts['inconsistentWallBoundary'] += 1
                    else: stages[terminal+'_'+label].append(max(0,elapsed))
    return dict(counts=dict(counts),cachedLocationsBeforeLoad=gauges,
                coreLifecycle={k:dict(min=min(v),max=max(v),samples=len(v)) for k,v in lifecycle.items()},
                milliseconds={k:describe(v) for k,v in sorted(stages.items())})


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('candidate',type=Path)
    parser.add_argument('--same-host', action='store_true', help='use a shared host clock for cross-process intervals')
    args = parser.parse_args()
    print(json.dumps(summarize(args.candidate, colocated=args.same_host),indent=2))
