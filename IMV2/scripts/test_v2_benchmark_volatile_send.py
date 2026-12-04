import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from v2_benchmark_volatile_send import gateway_window_counter_deltas, read_gateway_measurements, summary, summarize_volatile


class VolatileSendTests(unittest.TestCase):
    def test_window_counters_follow_node_and_actual_scrape_interval(self):
        def sample(node, lo, hi, value):
            return dict(node=node, samplingStartedAtUnixSeconds=lo, samplingCompletedAtUnixSeconds=hi,
                        body='im_v2_actor_transport_rpc_message_credit_waits_total{event="gateway_core_window_wait"} '+str(value))
        with TemporaryDirectory() as root:
            d = Path(root)
            rounds = [[sample(1, 9, 10.1, 2), sample(0, 10, 10.2, 100)],
                      [sample(0, 11, 11.2, 105), sample(1, 11.2, 11.4, 10)],
                      [sample(1, 12, 12.3, 15), sample(0, 12.3, 12.5, 113)]]
            (d/'gateway-metrics.jsonl').write_text(''.join(json.dumps(dict(time=13, samples=s))+'\n' for s in rounds))
            result = gateway_window_counter_deltas(read_gateway_measurements(d, 2)[2], 10, 13)
            self.assertEqual(result['0']['delta']['gatewayBatchWaits'], 13)
            self.assertEqual(result['1'], dict(samples=2, firstScrape=[11.2, 11.4], lastScrape=[12, 12.3],
                             delta=dict(gatewayBatchWaits=5)))

    def test_missing_or_reset_counters_are_unknown(self):
        rows = {0: [(1, 2, dict(a=8, b=4, c=1)), (3, 4, dict(a=1, c=1)), (5, 6, dict(a=12, b=5, c=1))],
                1: [(1, 2, dict(c=1))]}
        result = gateway_window_counter_deltas(rows, 1, 6)
        self.assertEqual(result['0']['delta'], dict(a=None, b=None, c=0))
        self.assertNotIn('1', result)

    def test_quantiles_use_weighted_buckets_and_keep_overflow(self):
        self.assertIsNone(summary({})['p99'])
        self.assertEqual(summary({2: 98, 100: 1, 1001: 1}), dict(count=100, p50=2, p99=100, overflow=1))
        self.assertEqual(summary({2: 98, 1001: 2})['p99'], 1001)

    def test_evidence_required_for_warm_send(self):
        with TemporaryDirectory() as root:
            d = Path(root)
            report = dict(authenticated=1)
            info = dict(messages=0, receipts=0, writerSessionsExecutingOtherSQL=0, sqlCallsAsSinkRole=0, markedWriterSessions=1)
            phase = dict(name='rate-2', messagesPerSecond=2, durationSeconds=4)
            row = dict(startTime=100.0, endTime=104.0, complete=True, commonWindowSeconds=4, cohortComplete=True,
                       cohortAcked=8, scheduled=8, ackPerSecond=2, sendDeferrals={}, sendServerRejections={},
                       sendWireSubmissions=8, sendAttemptTimeouts=0, sendRecoveryQueries=0,
                       windowSent=8, failures=0, overflow=0, endQueue=0, heartbeatsMissed=0)
            metric = 'im_v2_gateway_active_connections 1'
            (d/'gateway-metrics.jsonl').write_text(json.dumps(dict(time=102,samples=[dict(body=metric)]*2))+'\n')
            sql = d/'volatile-pg-reads.jsonl'
            def readings(last):
                sql.write_text('\n'.join(json.dumps(dict(t=t, policyReads=value, roomStateReads=7)) for t,value in [(99,4),(105,last)]))
            def hist(i):
                return d/f'volatile-gateway-{i}.hist'
            for i in range(2):
                (d/f'load-{i}.log').write_text(''.join(f'scenario phase=rate-2 second={t} active=1\n' for t in range(1,5)))
                hist(i).write_text(''.join(f'{t} 8:1 2:1 5:1 1:1\n' for t in range(100,104)))
            def run():
                with patch('run_v2_separate_core_benchmark.phase_summary', side_effect=lambda *a: dict(row)):
                    return summarize_volatile(d,[report]*2,[phase],2,2,2,info)['phases'][0]
            readings(4)
            self.assertTrue(run()['passed'])
            for event in ('sendAttemptTimeouts','sendRecoveryQueries'):
                row[event]=1
                self.assertFalse(run()['checks']['noRetries'])
                row[event]=0
            window = dict(phase='rate-2', startUnixMilliseconds=100000, endUnixMilliseconds=104000)
            (d/'scenario-start-barrier.json').write_text(json.dumps(dict(capacityWindow=window)))
            self.assertFalse(run()['checks']['fixedWindowRate'])
            report['capacityWindow'] = dict(window=window, scheduled=4, acknowledged=4)
            self.assertEqual(run()['fixedWindow']['ackPerSecond'], 2)
            self.assertTrue(run()['checks']['fixedWindowRate'])
            report['capacityWindow']['acknowledged'] = 3
            self.assertFalse(run()['passed'])
            report['capacityWindow']['acknowledged'] = 4
            info['requireSuccessfulOriginalSendTiming'] = True
            for i in range(2):
                hist(i).write_text(''.join(f'{t} 8:1 2:1 5:1 1:1 -\n' for t in range(100,104)))
            self.assertIsNone(run()['serverMs']['successfulOriginalSendToAck']['p99'])
            self.assertFalse(run()['passed'])
            for i in range(2):
                hist(i).write_text(''.join(f'{t} 1001:1 2:1 5:1 1:1 100:1\n' for t in range(100,104)))
            self.assertTrue(run()['checks']['successfulSendLatency'])
            self.assertFalse(run()['checks']['serverLatency'])
            for i in range(2):
                hist(i).write_text(''.join(f'{t} 8:1 2:1 5:1 1:1 8:1\n' for t in range(100,104)))
            self.assertTrue(run()['passed'])
            def require_plan():
                with patch('run_v2_separate_core_benchmark.phase_summary', side_effect=lambda *a: dict(row)):
                    return summarize_volatile(d,[report]*2,[phase],2,2,2,info,require_prepared=True)
            self.assertFalse(require_plan()['valid'])
            for i in range(2):
                with (d/f'load-{i}.log').open('a') as f:
                    f.write('prepared_paired_sends count=4 wall=0.01 seconds cpu_seconds=0.012\n')
                    f.write('scenario_cpu phase=rate-2 process_cpu_seconds=0.125\n')
            evidence = require_plan()
            self.assertTrue(evidence['phases'][0]['checks']['preparedBeforeBarrier'])
            self.assertEqual(evidence['preparedPlan'], {'messages': 8, 'loaderProcessCPUSeconds': .024})
            self.assertEqual(evidence['phases'][0]['loaderProcessCPUSeconds'], .25)
            info['requirePreparedOwnerRoutes'] = True
            (d/'volatile-core-cold-lookups.tsv').write_text('99000\n101000\n107000\n')
            measured = run()
            self.assertEqual(measured['refusedColdOwnerReads'], {'volatile-core-cold-lookups.tsv': 1})
            self.assertFalse(measured['checks']['noRefusedColdOwnerReads'])
            info.pop('requirePreparedOwnerRoutes')
            info['requireRecoveryReadProof'] = True
            self.assertFalse(run()['checks']['preparationSQL'])
            info.pop('requireRecoveryReadProof')
            readings(5)
            self.assertFalse(run()['checks']['preparationSQL'])
            readings(4)
            info['receipts']=1
            self.assertFalse(run()['passed'])
            info['receipts']=0
            row['sendDeferrals']={'DEFERRED_admissionUnavailable':1}
            self.assertFalse(run()['passed'])
            row['sendDeferrals']={}
            hist(0).unlink()
            self.assertFalse(run()['checks']['histogramCoverage'])
            sql.unlink()
            self.assertFalse(run()['checks']['preparationSQL'])


if __name__ == '__main__':
    unittest.main()
