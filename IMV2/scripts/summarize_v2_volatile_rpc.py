"""Summarize sampled calls started in a volatile-send phase. Output contains no identities."""
from collections import Counter, defaultdict
import json
from pathlib import Path
from summarize_v2_send_traces import (CORE_BATCH_INTERVALS, GATEWAY_BATCH_INTERVALS, percentiles, trace_rows)


def describe(values):
    return dict(samples=len(values), **percentiles(values)) if values else dict(samples=0)


def summarize(directory):
    summary = json.loads((directory/'volatile-summary.json').read_text())
    phase, = summary['phases']
    start, end = phase['startTime']*1000, phase['endTime']*1000
    stages, counts = defaultdict(list), Counter()
    batches, calls = defaultdict(list), []
    for path in [*sorted(directory.glob('gateway-*.log')), directory/'room-core.log']:
        for row in trace_rows(path):
            seg = row['segment']
            admitted = start <= row['startedAtUnixMilliseconds'] < end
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
    return dict(counts=dict(counts),cachedLocationsBeforeLoad=gauges,
                coreLifecycle={k:dict(min=min(v),max=max(v),samples=len(v)) for k,v in lifecycle.items()},
                milliseconds={k:describe(v) for k,v in sorted(stages.items())})


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('candidate',type=Path)
    print(json.dumps(summarize(parser.parse_args().candidate),indent=2))
