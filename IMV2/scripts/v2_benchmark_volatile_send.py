"""Report volatile direct-send acceptance separately from durable and receiver SLOs."""
from collections import Counter
import json
import math
import re
from v2_benchmark_capacity_10k import fixed_window_totals


def lines(path):
    if path.exists():
        with path.open() as f:
            yield from f


def summary(counts):
    n = sum(counts.values())
    if not n:
        return dict(count=0, p50=None, p99=None, overflow=0)
    def quantile(p):
        target, seen = math.ceil(n*p), 0
        for k in sorted(counts):
            seen += counts[k]
            if seen >= target:
                return k
        return None
    return dict(count=n, p50=quantile(.50), p99=quantile(.99), overflow=counts.get(1001, 0))


def gateway_window_counter_deltas(samples, start, end):
    """Use each node's own scrape bounds. Missing or decreasing counters have no proven delta."""
    result = {}
    for node, readings in sorted(samples.items()):
        rows = sorted((r for r in readings if start <= r[0] <= r[1] <= end), key=lambda r: r[0])
        if len(rows) < 2 or any(a[1] >= b[0] for a, b in zip(rows, rows[1:])):
            continue
        deltas = {}
        for name in sorted(set().union(*(r[2] for r in rows))):
            values = [r[2].get(name) for r in rows]
            deltas[name] = (values[-1] - values[0] if None not in values and
                            all(x <= y for x, y in zip(values, values[1:])) else None)
        result[str(node)] = dict(samples=len(rows), firstScrape=list(rows[0][:2]),
                                 lastScrape=list(rows[-1][:2]), delta=deltas)
    return result


GATEWAY_COUNTERS = {
    'localPrewriteReclaimedBatches': 'im_v2_actor_transport_rpc_message_credit_waits_total{event="gateway_core_local_prewrite_reclaimed"}',
    'localTransportWaitExpired': 'im_v2_actor_transport_rpc_rejections_total{reason="message_credit_wait_timeout"}',
    'localChannelUnwritable': 'im_v2_actor_transport_rpc_rejections_total{reason="channel_writable"}',
    'unsentSubmitItems': 'im_v2_room_actor_unsent_message_submits_total',
    'unsentRecoveryItems': 'im_v2_room_actor_unsent_message_recoveries_total',
    'sendNotAcceptedUnavailable': 'im_v2_gateway_message_operation_internal_failures_total{command="message_send_operation",disposition="not_accepted",reason="unavailable"}',
    'sendOutcomeUnknown': 'im_v2_gateway_message_operation_internal_failures_total{command="message_send_operation",disposition="outcome_unknown",reason="none"}',
    'gatewayBatchWaits': 'im_v2_actor_transport_rpc_message_credit_waits_total{event="gateway_core_window_wait"}',
    'gatewayBatchQueueFull': 'im_v2_actor_transport_rpc_rejections_total{reason="gateway_message_batch_queue_full"}',
    'gatewayBatchCreditExpired': 'im_v2_actor_transport_rpc_rejections_total{reason="gateway_core_window_wait_expired"}',
    **{key: f'im_v2_actor_transport_rpc_message_credit_waits_total{{event="{event}"}}' for key,event in (
        ('windowExpiredBeforeControl','gateway_core_wait_expired_before_control'),
        ('windowExpiredControlPending','gateway_core_wait_expired_control_pending'),
        ('windowExpiredControlFailed','gateway_core_wait_expired_control_failed'),
        ('windowExpiredAfterVerifiedControl','gateway_core_wait_expired_after_verified_control'),
        ('windowControlsExpanded','gateway_core_window_demand_expanded'))},
    'sendNotAcceptedOverloaded': 'im_v2_gateway_message_operation_internal_failures_total{command="message_send_operation",disposition="not_accepted",reason="overloaded"}',
}


def read_gateway_measurements(directory, nodes):
    active = []
    credit_samples = []
    credit_by_node = {}
    for line in lines(directory/'gateway-metrics.jsonl'):
        row = json.loads(line)
        values = [re.search(r'^im_v2_gateway_active_connections (\d+)$', s.get('body',''), re.M) for s in row['samples']]
        combined = Counter()
        for sample in row['samples']:
            counters = {}
            for key, metric in GATEWAY_COUNTERS.items():
                match = re.search(r'^'+re.escape(metric)+r' (\d+)$', sample.get('body',''), re.M)
                if match: counters[key] = int(match[1])
            combined.update(counters)
            node = sample.get('node')
            lo, hi = sample.get('samplingStartedAtUnixSeconds'), sample.get('samplingCompletedAtUnixSeconds')
            if node is not None and lo is not None and hi is not None:
                credit_by_node.setdefault(node, []).append((lo, hi, counters))
        if len(values)==nodes and all(values):
            active.append((row['time'], sum(int(v[1]) for v in values)))
            credit_samples.append((row['time'],combined))
    return active, credit_samples, credit_by_node


def summarize_volatile(directory, reports, phases, population, nodes, parts, facts, *, require_prepared=False):
    from run_v2_separate_core_benchmark import phase_summary
    barrier = directory/'scenario-start-barrier.json'
    window = json.loads(barrier.read_text()).get('capacityWindow') if barrier.exists() else None
    histograms = []
    for i in range(nodes):
        rows = {}
        for line in lines(directory/f'volatile-gateway-{i}.hist'):
            sec, *fields = line.split()
            if len(fields) not in (4, 5) or int(sec) in rows:
                raise ValueError('invalid gateway histogram')
            rows[int(sec)] = [{int(k):int(v) for k,v in (x.split(':') for x in f.split(','))} if f != '-' else {} for f in fields]
        histograms.append(rows)
    active, credit_samples, credit_by_node = read_gateway_measurements(directory, nodes)
    valid = (len(reports)==parts and sum(r['authenticated'] for r in reports)==population and
             facts['messages']==facts['receipts']==facts['writerSessionsExecutingOtherSQL']==facts['sqlCallsAsSinkRole']==0 and facts['markedWriterSessions']>0)
    read_counters = [json.loads(line) for line in lines(directory/'volatile-pg-reads.jsonl')]
    sender_online = []
    sender_cpu = []
    prepared = []
    for i in range(parts):
        seconds, cpu = {}, {}
        for line in lines(directory/f'load-{i}.log'):
            match = re.search(r'scenario phase=(\S+) second=(\d+) active=(\d+)',line)
            if match:
                name, sec, online = match.groups()
                seconds[(name,int(sec))] = int(online)
            elif match := re.match(r'scenario_cpu phase=(\S+) process_cpu_seconds=([\d.]+)',line):
                cpu[match[1]] = float(match[2])
            elif match := re.match(r'prepared_paired_sends count=(\d+) wall=.* cpu_seconds=([\d.]+)',line):
                prepared.append((i, int(match[1]), float(match[2])))
        sender_online.append(seconds)
        sender_cpu.append(cpu)
    results = []
    for phase in phases:
        rate = phase['messagesPerSecond']
        if not rate or not phase['name'].startswith('rate-'):
            continue
        row = phase_summary(reports, phase['name'], rate, phase['durationSeconds'], 0)
        if not row:
            results.append(dict(name=phase['name'], passed=False))
            continue
        a,b = row['startTime'],row['endTime']
        if len(sender_cpu) == parts and all(phase['name'] in cpu for cpu in sender_cpu):
            row['loaderProcessCPUSeconds'] = round(sum(cpu[phase['name']] for cpu in sender_cpu), 3)
        buckets = [Counter() for _ in range(5)]
        contributions = []
        # A sustained average can hide short bursts. Report the worst aligned complete
        # five-second P99 as a diagnostic, independent of the whole-phase SLO.
        block_origin = math.ceil(a)
        five_seconds = {}
        # Only complete wall seconds common to all senders; no interpolation of percentile values.
        for nodesecs in histograms:
            count=0
            for sec, stages in nodesecs.items():
                if a<=sec and sec+1<=b:
                    for acc, data in zip(buckets, stages): acc.update(data)
                    count+=sum(stages[0].values())
                    block = (sec-block_origin)//5
                    if block_origin + (block+1)*5 <= b:
                        five_seconds.setdefault(block,Counter()).update(stages[0])
            contributions.append(count)
        online = [n for t,n in active if a<=t<=b]
        row['serverMs'] = {k:summary(c) for k,c in zip(('chunkToAck','chunkToExecution','executionToResult','resultToAck','successfulOriginalSendToAck'),buckets)}
        # Include samples on either side so a zero delta covers the entire measured window.
        before=[r for r in read_counters if r['t']<=a]
        after=[r for r in read_counters if r.get('startedAt', r['t'])>=b]
        keys = ('policyReads','roomStateReads','recoveryReads') if facts.get('requireRecoveryReadProof') else ('policyReads','roomStateReads')
        if facts.get('requireRoomLookupReadProof'):
            keys += ('ownerRouteReads',)
        delta = {k:after[0][k]-before[-1][k] for k in keys} if (before and after and
            all(k in before[-1] and k in after[0] for k in keys)) else None
        row['preparationSQLDelta']=delta
        # Each line denotes a refused lookup, before SQL, in the explicitly isolated build.
        audit = {p.name: sum(a*1000 <= int(t) < b*1000 for t in lines(p))
                 for p in directory.glob('volatile-*-cold-lookups.tsv')}
        row['refusedColdOwnerReads'] = audit
        inside = [(t,v) for t,v in credit_samples if a <= t <= b]
        row['gatewayCounterByNode'] = gateway_window_counter_deltas(credit_by_node, a, b)
        if len(inside) >= 2:
            row['gatewayCounterSampleSeconds'] = round(inside[-1][0]-inside[0][0],3)
            row['gatewayCounterDelta'] = {k:inside[-1][1][k]-inside[0][1][k] for k in GATEWAY_COUNTERS}

        row['worstFiveSecondServerP99Ms'] = max((summary(c)['p99'] for c in five_seconds.values()),default=None)
        row['onlineSamples']=len(online)
        row['minimumOnline']=min(online,default=0)
        row['gatewayMeasuredFrames']=contributions
        client_samples = [sum(res[(phase['name'],sec)] for res in sender_online)
                          for sec in range(1,phase['durationSeconds']+1)
                          if all((phase['name'],sec) in res for res in sender_online)]
        row['clientOnlineSampleSeconds'] = len(client_samples)
        row['minimumClientOnline'] = min(client_samples,default=0)
        expected = max(0, math.floor(b) - math.ceil(a)) * rate
        row['checks'] = dict(
            databaseAndLoaders=valid,
            fullWindow=row['complete'] and row['commonWindowSeconds'] >= phase['durationSeconds'] * .9,
            preparationSQL=delta is not None and all(x == 0 for x in delta.values()),
            online=(row['minimumOnline'] == population and row['minimumClientOnline'] == population
                    and len(client_samples) == phase['durationSeconds']),
            histogramCoverage=expected > 0 and all(contributions) and sum(contributions) >= expected * .98,
            serverLatency=0 < (row['serverMs']['chunkToAck']['p99'] or 1001) <= 100,
            cohortComplete=row['cohortComplete'] and row['cohortAcked'] == row['scheduled'],
            offeredRate=abs(row['scheduled']/phase['durationSeconds']-rate) <= rate*.005,
            acknowledgedRate=abs(row['ackPerSecond']-rate) <= rate*.005,
            noRetries=not any(row['sendDeferrals'].values()) and not any(row['sendServerRejections'].values())
                and row['sendWireSubmissions'] == row['windowSent']
                and row['sendAttemptTimeouts'] == 0 and row['sendRecoveryQueries'] == 0,
            noBacklogOrLoss=not (row['failures'] or row['overflow'] or row['endQueue'] or row['heartbeatsMissed']),
        )
        if window and window['phase'] == phase['name']:
            scheduled, acknowledged = fixed_window_totals(window, reports, parts)
            seconds = (window['endUnixMilliseconds'] - window['startUnixMilliseconds']) / 1000
            fixed_rate = acknowledged / seconds if acknowledged is not None and seconds > 0 else None
            row['fixedWindow'] = dict(**window, scheduled=scheduled, acknowledged=acknowledged,
                                      ackPerSecond=round(fixed_rate, 2) if fixed_rate is not None else None)
            row['checks']['fullWindow'] &= round(b * 1000) >= window['endUnixMilliseconds']
            row['checks']['fixedWindowRate'] = (
                seconds == phase['durationSeconds'] and fixed_rate is not None
                and abs(fixed_rate-rate) <= rate*.005 and abs(scheduled/seconds-rate) <= rate*.005)
        if facts.get('requirePreparedOwnerRoutes'):
            row['checks']['noRefusedColdOwnerReads'] = not any(audit.values())
        if facts.get('requireSuccessfulOriginalSendTiming'):
            successes = row['serverMs']['successfulOriginalSendToAck']
            row['checks']['successfulSendCoverage'] = expected > 0 and successes['count'] >= expected * .98
            row['checks']['successfulSendLatency'] = successes['p99'] is not None and successes['p99'] <= 100
        row['passed'] = all(row['checks'].values())
        results.append(row)
    plan = None
    if len(prepared) == parts and len({i for i,_,_ in prepared}) == parts:
        plan = dict(messages=sum(n for _,n,_ in prepared), loaderProcessCPUSeconds=round(sum(t for _,_,t in prepared),3))
    if require_prepared:
        planned = sum(math.floor(math.nextafter(p['messagesPerSecond']*p['durationSeconds'], math.inf)) for p in phases)
        for row in results:
            ok = plan is not None and plan['messages'] == planned and 'loaderProcessCPUSeconds' in row
            row.setdefault('checks', {})['preparedBeforeBarrier'] = ok
            row['passed'] = row['passed'] and ok
            valid = valid and ok
    return dict(valid=bool(valid and results), databaseProof=facts, phases=results, preparedPlan=plan)
