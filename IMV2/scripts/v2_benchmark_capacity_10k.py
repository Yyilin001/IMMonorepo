"""Independent evidence for the 50,000-connection, 10,000-msg/s gate."""
import json
import math
import re

from summarize_v2_send_traces import trace_rows


CONNECTIONS = 50_000
MESSAGES_PER_SECOND = 10_000
WINDOW_SECONDS = 90
PHASE_PADDING_SECONDS = 5
ACK_P99_MILLISECONDS = 100


ROOM_CDC_DRAIN_SQL = """
    SELECT json_build_object(
        'sourceRooms', count(*),
        'roomsBehind', count(*) FILTER (
            WHERE progress.room_id IS NULL OR
                (progress.delivered_through, progress.delivered_event_id) < (source.room_sequence, source.event_id)),
        'pendingRooms', (SELECT count(*) FROM im_v2.room_dispatch_progress
            WHERE (pending_through, pending_event_id) > (delivered_through, delivered_event_id)),
        'unfinishedPages', (SELECT count(*) FROM im_v2.room_dispatch_progress WHERE active_sequence IS NOT NULL),
        'slotUsable', EXISTS (
            SELECT 1 FROM pg_catalog.pg_replication_slots slot
            CROSS JOIN im_v2.room_dispatch_cdc_checkpoint checkpoint
            WHERE checkpoint.singleton AND slot.slot_name='imv2_room_dispatch'
                AND slot.database=current_database() AND slot.plugin='pgoutput'
                AND slot.wal_status IN ('reserved','extended')
                AND slot.confirmed_flush_lsn>=checkpoint.snapshot_lsn))
    FROM (SELECT DISTINCT ON (room_id) room_id, room_sequence, event_id
          FROM im_v2.room_dispatch_facts ORDER BY room_id DESC, room_sequence DESC, event_id DESC) source
    LEFT JOIN im_v2.room_dispatch_progress progress ON progress.room_id=source.room_id
"""


def fixed_window_totals(window, reports, partitions):
    counters = [report.get('capacityWindow') for report in reports]
    if window is None or len(counters) != partitions or not all(
            isinstance(counter, dict) and counter.get('window') == window
            and all(type(counter.get(field)) is int and counter[field] >= 0 for field in ('scheduled', 'acknowledged'))
            for counter in counters):
        return None, None
    return sum(counter['scheduled'] for counter in counters), sum(counter['acknowledged'] for counter in counters)


def capacity_window_offset(phases, measurement_phase):
    elapsed = 0
    for phase in phases:
        if phase['name'] == measurement_phase:
            if phase['durationSeconds'] < WINDOW_SECONDS + 2 * PHASE_PADDING_SECONDS:
                raise ValueError('the capacity phase needs 90 measured seconds and five seconds at each edge')
            return elapsed + PHASE_PADDING_SECONDS
        elapsed += phase['durationSeconds']
    raise ValueError('capacity phase does not exist')


def active_connections(directory, phase, phase_windows, start, end):
    pattern = re.compile(rf'scenario phase={re.escape(phase)} second=(\d+) active=(\d+) ')
    minima = []
    for index, phase_window in enumerate(phase_windows):
        phase_started = phase_window['startedAtUnixMilliseconds']
        first = max(1, math.ceil((start - phase_started) / 1000))
        limit = math.ceil((end - phase_started) / 1000)
        if limit - first != WINDOW_SECONDS:
            return dict(complete=False, minimumObservedConnections=None)
        try:
            with (directory / f'load-{index}.log').open() as log:
                observations = [(int(match[1]), int(match[2])) for line in log
                                if (match := pattern.search(line)) and first <= int(match[1]) < limit]
        except OSError:
            return dict(complete=False, minimumObservedConnections=None)
        if [second for second, _ in observations] != list(range(first, limit)):
            return dict(complete=False, minimumObservedConnections=None)
        minima.append(min(count for _, count in observations))
    # Combining shard minima is a conservative population lower bound at the
    # observed ticks, independent of skew between reporting boundaries.
    return dict(complete=True, minimumObservedConnections=sum(minima))


def gateway_ack_samples(directory, gateways, start, end):
    elapsed = []
    counts = []
    missing = 0
    input_errors = 0
    for index in range(gateways):
        count = 0
        try:
            for trace in trace_rows(directory / f'gateway-{index}.log'):
                if trace['segment'] != 'gateway' or not start <= trace['startedAtUnixMilliseconds'] < end:
                    continue
                boundaries = ('gateway_chunk_to_dispatch', 'result_ready_to_ack_write')
                spans = [span for span in trace['spans'] if span['stage'] in boundaries]
                if [span['stage'] for span in spans] != list(boundaries):
                    missing += 1
                    continue
                received, written = spans
                delta = written['startMilliseconds'] + written['durationMilliseconds'] - received['startMilliseconds']
                if not math.isfinite(delta) or delta < 0:
                    missing += 1
                    continue
                elapsed.append(delta)
                count += 1
        except (OSError, ValueError, KeyError, TypeError):
            input_errors += 1
        counts.append(count)
    elapsed.sort()
    p99 = elapsed[math.ceil(.99 * len(elapsed)) - 1] if elapsed else None
    return dict(p99Milliseconds=p99, attempts=len(elapsed), attemptsByGateway=counts,
                missingBoundaryAttempts=missing, unreadableGateways=input_errors)


def capacity_10k_report(directory, result, reports, partitions, gateways, *, diagnostic):
    phase = result.get('measurementPhase', '')
    windows = [p for report in reports for p in report.get('scenarioPhases', ()) if p['name'] == phase]
    try:
        window = json.loads((directory/'scenario-start-barrier.json').read_text())['capacityWindow']
        start, end = window['startUnixMilliseconds'], window['endUnixMilliseconds']
        if (window['phase'] != phase or type(start) is not int or type(end) is not int
                or end - start != WINDOW_SECONDS * 1000):
            raise ValueError('invalid shared measurement interval')
    except (OSError, ValueError, KeyError, TypeError):
        window = None
        start = end = 0
    common = 0
    if window is not None and len(windows) == partitions and all(
            type(p.get('startedAtUnixMilliseconds')) is int and type(p.get('endedAtUnixMilliseconds')) is int
            for p in windows):
        common = max(0, min(end, *(p['endedAtUnixMilliseconds'] for p in windows))
                     - max(start, *(p['startedAtUnixMilliseconds'] for p in windows))) / 1000
    online = active_connections(directory, phase, windows, start, end) if common == WINDOW_SECONDS else dict(
        complete=False, minimumObservedConnections=None)
    latency = gateway_ack_samples(directory, gateways, start, end) if window is not None else None
    offered, acknowledged = fixed_window_totals(window, reports, partitions)
    rate = acknowledged / WINDOW_SECONDS if acknowledged is not None else None
    checks = dict(
        fullWindow=common >= WINDOW_SECONDS and result.get('steadyStateCompleted') is True,
        onlinePopulation=online['complete'] and online['minimumObservedConnections'] == CONNECTIONS,
        offeredVolume=offered is not None and offered >= WINDOW_SECONDS * MESSAGES_PER_SECOND,
        acknowledgedThroughput=rate is not None and rate >= MESSAGES_PER_SECOND,
        foreground=result.get('foregroundDelivery', {}).get('passed') is True,
        cdcDrain=result.get('roomCDCDrain', {}).get('passed') is True,
        quality=result.get('qualityPassed') is True,
        serverAckLatency=bool(latency and latency['attempts'] >= 100 and all(latency['attemptsByGateway'])
            and latency['missingBoundaryAttempts'] == 0 and latency['unreadableGateways'] == 0
            and latency['p99Milliseconds'] <= ACK_P99_MILLISECONDS),
    )
    return dict(passed=not diagnostic and all(checks.values()), diagnostic=diagnostic, checks=checks,
                targets=dict(connections=CONNECTIONS, commonWindowSeconds=WINDOW_SECONDS,
                             acknowledgementsPerSecond=MESSAGES_PER_SECOND, serverAckP99Milliseconds=ACK_P99_MILLISECONDS),
                commonWindowSeconds=common, measurementWindow=window, scheduledMessages=offered,
                acknowledgedMessages=acknowledged, acknowledgedMessagesPerSecond=rate,
                population=online, sampledGatewayAckLatency=latency)
