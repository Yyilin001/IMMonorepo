"""Summarize sampled calls started in a volatile-send phase. Output contains no identities."""
from collections import Counter, defaultdict
import json
import math
from pathlib import Path
from summarize_v2_send_traces import (CORE_BATCH_INTERVALS, GATEWAY_BATCH_INTERVALS, percentiles, trace_rows)


def describe(values):
    return dict(samples=len(values), **percentiles(values)) if values else dict(samples=0)


# All boundaries come from the same room turn and process clock. The worker to
# finalization interval also includes the caller resuming after the worker.
ROOM_TURN_BOUNDARIES = (
    ('room_queue_wait', False), ('turn_execute_dispatch', False),
    ('turn_executor_enter', False), ('prepared_batch_ready', False),
    ('owner_dispatcher_queue_to_claim', False), ('owner_dispatcher_claim_to_worker', True),
    ('post_commit_finalization', False), ('post_commit_finalization', True),
    ('turn_execute_return', False),
)
ROOM_TURN_INTERVALS = ('queueToDispatch','dispatchToExecutor','executorToPrepared',
    'preparedToWriteQueue','writeQueueToWorker','workerToFinalization','finalization','finalizationToReturn')


# Only compare matched preparation phases of the same completed physical turn.
PREPARATION_MARKS = ('turn_executor_enter', 'prepared_batch_enter', 'turn_prepare_closure_enter',
                     'messaging_prepare_enter', 'persistence_prepare_enter', 'prepared_batch_ready')
PREPARATION_INTERVALS = ('executorToPreparation', 'preparationToClosure', 'closureToMessaging',
                         'messagingToPersistence', 'persistenceToPrepared')

def physical_room_turn(spans):
    by_stage = defaultdict(list)
    for s in spans:
        by_stage[s['stage']].append(s)
    points = []
    for stage, use_end in ROOM_TURN_BOUNDARIES:
        if len(by_stage[stage]) != 1:
            return None
        s, = by_stage[stage]
        value = s['startMilliseconds'] + (s['durationMilliseconds'] if use_end else 0)
        if not math.isfinite(value) or (points and value < points[-1]):
            return None
        points.append(value)
    # Only the head of a successful cross-room physical group records this
    # boundary, after execution & connection reuse check, before finishedWrite.
    group = by_stage['owner_cross_room_execute']
    split = None
    if len(group) == 1:
        done = group[0]['startMilliseconds'] + group[0]['durationMilliseconds']
        if points[5] <= done <= points[6]:
            split = (done-points[5], points[6]-done)
    ready = by_stage['owner_write_ready_to_resume']
    handoff = None
    if len(ready) == 1:
        result = ready[0]['startMilliseconds']
        wake = result + ready[0]['durationMilliseconds']
        if points[5] <= result <= wake <= points[6]:
            handoff = (result-points[5], wake-result, points[6]-wake)
    return [b-a for a,b in zip(points,points[1:])], split, handoff


def summarize(directory, *, colocated=False, first_seconds=None):
    summary = json.loads((directory/'volatile-summary.json').read_text())
    phase, = summary['phases']
    start, end = phase['startTime']*1000, phase['endTime']*1000
    if first_seconds is not None:
        if first_seconds <= 0 or not math.isfinite(first_seconds): raise ValueError('first_seconds must be finite and positive')
        end = min(end, start + first_seconds * 1000)
    stages, counts = defaultdict(list), Counter()
    emissions, waits, part_counts = defaultdict(list), [], Counter()
    batches, calls = defaultdict(list), []
    gateways, cores = defaultdict(list), defaultdict(list)
    control_calls, control_services = defaultdict(list), defaultdict(list)
    items, turns = defaultdict(list), defaultdict(list)
    single_turns = 0
    preparations = []
    turn_intervals, slow_turns, group_heads, write_replies = [], Counter(), [], []
    per_second = [Counter() for _ in range(math.ceil((end-start)/1000))]
    progress_marks = {
        'gateway': {'gateway_send_dispatch', 'rpc_message_batch_queued'},
        'gateway_rpc_batch': {'rpc_wire_frame_written', 'rpc_wire_terminal_received'},
        'room_rpc_batch': {'receiver_dispatch', 'receiver_batch_first_room_result', 'receiver_result_ready'},
        'room_actor': {'turn_execute_return'},
        'room_rpc_item': {'item_result_published', 'item_collected'},
    }
    for path in [*sorted(directory.glob('gateway-*.log')), directory/'room-core.log']:
        for row in trace_rows(path):
            seg = row['segment']
            admitted = start <= row['startedAtUnixMilliseconds'] < end
            if seg in ('gateway_window_control','core_window_control') and len(row['operations']) == 1:
                # Control attempt IDs correlate the processes. Never subtract their clocks.
                if seg == 'core_window_control' or admitted:
                    data = {s['stage']:s['durationMilliseconds'] for s in row['spans']
                            if s['stage'].startswith('control_') and s['stage'] != 'control_grant_observed'}
                    if seg == 'gateway_window_control':
                        marks = {s['stage']:s['startMilliseconds'] for s in row['spans']}
                        for label, first, last in (
                                ('control_call_to_nio', 'control_call_to_verified_grant', 'rpc_wire_request_queued'),
                                ('control_nio_to_enqueue', 'rpc_wire_request_queued', 'rpc_wire_frame_enqueued'),
                                ('control_enqueued_to_terminal', 'rpc_wire_frame_enqueued', 'rpc_wire_terminal_received'),
                                ('control_terminal_to_grant', 'rpc_wire_terminal_received', 'control_grant_observed')):
                            if first in marks and last in marks and marks[first] <= marks[last]:
                                data[label] = marks[last] - marks[first]
                    (control_calls if seg == 'gateway_window_control' else control_services)[row['operations'][0]].append(data)
            for span in row['spans']:
                if span['stage'] in progress_marks.get(seg, ()):
                    when = row['startedAtUnixMilliseconds'] + span['startMilliseconds']
                    if start <= when < end:
                        per_second[int((when-start)//1000)][span['stage']] += 1
            if colocated and seg in ('gateway_rpc_batch','room_rpc_batch') and start-60_000 <= row['startedAtUnixMilliseconds'] <= end+60_000:
                key = tuple(row['operations'])
                boundary = {s['stage']:row['startedAtUnixMilliseconds']+s['startMilliseconds'] for s in row['spans']
                            if s['stage'] in ('rpc_wire_frame_written','receiver_decoded_frame_to_auth','rpc_wire_frame_enqueued','rpc_wire_terminal_received','rpc_wire_first_part_received',
                                'receiver_authentication','receiver_batch_first_room_result','receiver_result_ready')}
                (gateways if seg=='gateway_rpc_batch' else cores)[key].append((admitted,boundary))
            # Parts belong to one physical call. A retried operation may appear
            # in several calls; retain their process-local lifetimes separately.
            if seg == 'room_rpc_batch' and 'durationMilliseconds' in row and start-60_000 <= row['startedAtUnixMilliseconds'] < end:
                begin = row['startedAtProcessMilliseconds']
                parts = [(begin+s['startMilliseconds'], begin+(s['startMilliseconds']+s['durationMilliseconds']))
                         for s in row['spans'] if s['stage']=='receiver_batch_part_write']
                if admitted: part_counts[len(parts)] += 1
                for op in set(row['operations']):
                    emissions[row['processID'],op].append((begin,begin+row['durationMilliseconds'],parts))
            # A batch may start after the window while completing a call from inside it.
            if not admitted and (seg not in ('gateway_rpc_batch','room_actor') or not end <= row['startedAtUnixMilliseconds'] <= end+60_000):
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
                                          'receiver_frame_to_task','receiver_message_worker_wait','receiver_task_to_endpoint','receiver_endpoint_to_auth',
                                          'receiver_task_to_envelope','receiver_envelope_to_invocation','receiver_invocation_to_argument',
                                          'receiver_argument_decode','receiver_argument_to_endpoint','receiver_part_encode',
                                          'receiver_part_inline_admission','receiver_part_submit_to_loop',
                                          'receiver_part_loop_enqueue','receiver_part_loop_to_write_complete'):
                            stages[s['stage']].append(s['durationMilliseconds'])
            elif seg == 'room_rpc_item' and admitted:
                interval('itemTaskScheduling', 'item_task_queued', 'item_task_started')
                interval('itemRoomResolution', 'item_task_started', 'item_room_resolved')
                interval('itemHostInvocation', 'item_room_resolved', 'item_room_returned')
                interval('itemReturnToCollection', 'item_room_returned', 'item_collected')
                interval('itemPublishToCollection', 'item_result_published', 'item_collected')
                interval('itemPublishToEnqueue', 'item_result_published', 'item_result_enqueued')
                interval('itemReadyToCollection', 'item_result_enqueued', 'item_collected')
                if len(row['operations'])==len(marks['item_result_published'])==len(marks['item_collected'])==1:
                    base = row['startedAtProcessMilliseconds']
                    waits.append(((row['processID'],row['operations'][0]),base+marks['item_result_published'][0],base+marks['item_collected'][0]))
                interval('itemResolutionToPublish', 'item_room_resolved', 'item_result_published')
                for label, first, last in (
                        ('itemResolvedToAuthorizedInvoke','item_room_resolved','host_invoke_enter'),
                        ('itemRoomActorHandoff','host_lane_dispatch','lane_submit_enter'),
                        ('itemRoomBudgetAndEnqueue','lane_submit_enter','lane_admitted'),
                        ('itemResumedToHandleReturn','lane_submit_resumed','host_lane_return'),
                        ('itemHandleReturnToHostReturn','host_lane_return','item_room_returned')):
                    interval(label, first, last)
                direct = bool(marks['item_result_published'])
                returned = marks['item_result_published'] if direct else marks['item_room_returned']
                if len(row['operations']) == 1 and len(returned) == len(marks['item_room_resolved']) == 1:
                    base = row['startedAtProcessMilliseconds']
                    items[(row['processID'], row['operations'][0])].append(
                        (base + marks['item_room_resolved'][0], base + returned[0],
                         base + marks['lane_submit_resumed'][0] if len(marks['lane_submit_resumed']) == 1 else None,
                         base + marks['item_collected'][0] if len(marks['item_collected']) == 1 else None, direct))
            elif seg == 'room_actor':
                if admitted:
                    if len(row['operations']) == 1:
                        single_turns += 1
                        turn = physical_room_turn(spans)
                        if turn is not None:
                            durations, group_head, handoff = turn
                            turn_intervals.append(durations)
                            if all(len(marks[key]) == 1 for key in PREPARATION_MARKS):
                                times = [marks[key][0] for key in PREPARATION_MARKS]
                                if all(math.isfinite(v) for v in times) and all(a <= b for a,b in zip(times,times[1:])):
                                    preparations.append([b-a for a,b in zip(times,times[1:])])
                            if group_head is not None: group_heads.append(group_head)
                            if handoff is not None: write_replies.append(handoff)
                            if sum(durations) >= 100:
                                slow_turns[ROOM_TURN_INTERVALS[durations.index(max(durations))]] += 1
                    for s in spans:
                        if s['stage'] in ('room_queue_wait','room_consumer_start_wait','room_queue_after_consumer_start',
                                          'owner_worker_busy','owner_cross_room_execute','owner_ready_wait'):
                            stages[s['stage']].append(s['durationMilliseconds'])
                # A multi-operation turn records the admission time of its head only.
                if len(row['operations']) == 1 and len(marks['room_queue_wait']) == len(marks['turn_execute_return']) == 1:
                    base = row['startedAtProcessMilliseconds']
                    turns[(row['processID'], row['operations'][0])].append(
                        (base + marks['room_queue_wait'][0], base + marks['turn_execute_return'][0],
                         next((base + s['startMilliseconds'] + s['durationMilliseconds'] for s in spans
                               if s['stage'] == 'lane_finish'), None)))
    for key, attempts in items.items():
        for resolved, returned, resumed, collected, direct in attempts:
            matches = [(queued, finished, settled) for queued, finished, settled in turns.get(key, ())
                       if resolved <= queued <= finished <= returned]
            if len(matches) != 1 or sum(lo <= matches[0][0] <= matches[0][1] <= hi for lo, hi, *_ in attempts) != 1:
                counts['itemMissingOrAmbiguousTurn'] += 1
                continue
            queued, finished, settled = matches[0]
            if settled is not None and resumed is not None and finished <= settled <= resumed <= returned:
                stages['itemTurnReturnToLaneFinish'].append(settled - finished)
                stages['itemLaneFinishToCallerResumption'].append(resumed - settled)
            stages['itemResolvedToRoomQueue'].append(queued - resolved)
            stages['itemRoomQueueToExecutionReturn'].append(finished - queued)
            stages['itemExecutionReturnToPublish' if direct else 'itemExecutionReturnToHostReturn'].append(returned - finished)
            if collected is not None and returned <= collected:
                stages['itemExecutionReturnToCollection'].append(collected - finished)
    overlap_total, wait_total, during, matched = 0., 0., 0, 0
    for key,lo,hi in waits:
        physical = [parts for a,b,parts in emissions.get(key,()) if a <= lo <= hi <= b]
        if len(physical) != 1: continue
        parts, = physical
        # Each batch has one ordered part writer. Sum interval intersections;
        # no measurement crosses processes or compares independent quantiles.
        overlap = sum(max(0., min(hi,b)-max(lo,a)) for a,b in parts)
        overlap_total += overlap
        wait_total += hi-lo
        matched += 1
        during += any(a<=lo<b for a,b in parts)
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
    control_stages, paired = defaultdict(list), 0
    control_shares = []
    for attempt, client in control_calls.items():
        server = control_services.get(attempt, ())
        if len(client) == len(server) == 1:
            paired += 1
            for sample in (client[0], server[0]):
                for stage, duration in sample.items(): control_stages[stage].append(duration)
            elapsed = client[0].get('control_call_to_verified_grant', 0)
            queued = server[0].get('control_frame_to_task')
            if elapsed > 0 and queued is not None and 0 <= queued <= elapsed:
                control_shares.append(100 * queued / elapsed)
    return dict(windowControls=dict(sampledGatewayCalls=sum(map(len,control_calls.values())), matched=paired,
                    milliseconds={stage:describe(values) for stage,values in control_stages.items()},
                    coreTaskWaitSharePercent=describe(control_shares),
                    coreTaskWaitOverHalf=sum(v>50 for v in control_shares)),
                singleRoomPhysicalTurns=dict(sampled=single_turns, complete=len(turn_intervals),
                    totalMilliseconds=describe([sum(d) for d in turn_intervals]),
                    milliseconds={label:describe(list(values)) for label,values in zip(ROOM_TURN_INTERVALS,zip(*turn_intervals))},
                    longestIntervalForTurnsAtLeast100ms=dict(slow_turns),
                    dispatchToPreparedMs=describe([v[1]+v[2] for v in turn_intervals]),
                    preparation=dict(samples=len(preparations), milliseconds={
                        key:describe([v[i] for v in preparations]) for i,key in enumerate(PREPARATION_INTERVALS)}),
                    writeReplies=dict(samples=len(write_replies),
                        workerToResultMs=describe([v[0] for v in write_replies]),
                        resultToWakeMs=describe([v[1] for v in write_replies]),
                        wakeToFinalizationMs=describe([v[2] for v in write_replies])),
                    successfulCrossRoomGroupHeads=dict(samples=len(group_heads),
                        workerToGroupResultMs=describe([a for a,b in group_heads]),
                        groupResultToFinalizationMs=describe([b for a,b in group_heads]),
                        longerAfterGroupResult=sum(b>a for a,b in group_heads))),
                collectorWaitOverlap=dict(sampled=len(waits),matched=matched,publishedDuringEmission=during,
                    totalWaitMs=round(wait_total,3),overlapMs=round(overlap_total,3)),
                partCallsPerSampledBatch=dict(sorted(part_counts.items())),counts=dict(counts),sampledBoundariesBySecond=[dict(c) for c in per_second],cachedLocationsBeforeLoad=gauges,
                coreLifecycle={k:dict(min=min(v),max=max(v),samples=len(v)) for k,v in lifecycle.items()},
                milliseconds={k:describe(v) for k,v in sorted(stages.items())})


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('candidate',type=Path)
    parser.add_argument('--same-host',action='store_true',help='correlate both ends using a shared host wall clock')
    parser.add_argument('--first-seconds',type=float,help='only include samples starting in this prefix of the common phase')
    args = parser.parse_args()
    print(json.dumps(summarize(args.candidate,colocated=args.same_host,first_seconds=args.first_seconds),indent=2))
