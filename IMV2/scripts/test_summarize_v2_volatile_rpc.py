import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from summarize_v2_volatile_rpc import summarize


class VolatileRPCSummaryTests(unittest.TestCase):
    def test_correlates_only_one_attempt_on_same_gateway_even_if_it_finishes_after_window(self):
        with TemporaryDirectory() as tmp:
            p = Path(tmp)
            (p/'volatile-summary.json').write_text(json.dumps({'phases':[dict(startTime=1,endTime=2)]}))
            def row(kind,proc,op,wall,offset,spans):
                return 'send_path='+json.dumps(dict(segment=kind,processID=proc,operations=[op],startedAtUnixMilliseconds=wall,
                    startedAtProcessMilliseconds=offset,spans=[dict(stage=k,startMilliseconds=v,durationMilliseconds=0) for k,v in spans]))+'\n'
            call = [('rpc_message_batch_queued',2),('rpc_message_batch_return',30)]
            wire = [('rpc_wire_frame_enqueued',4)]
            log = ''.join(row('gateway','a',op,1999,100,call) for op in ['one','duplicate','missing'])
            log += ''.join(row('gateway_rpc_batch',pid,op,2001,offset,wire) for pid,op,offset in
                [('a','one',110),('b','one',112),('a','one',200),('a','duplicate',110),('a','duplicate',112)])
            (p/'gateway-0.log').write_text(log)
            (p/'room-core.log').touch()
            (p/'gateway-metrics.jsonl').write_text(json.dumps(dict(time=.9,samples=[dict(body='im_v2_room_actor_cached_locations 9')]))+'\n')
            result=summarize(p)
            self.assertEqual(result['cachedLocationsBeforeLoad'],{'0':9})
            self.assertEqual(result['counts']['ambiguousBatch'],1)
            self.assertEqual(result['counts']['noMatchingPhysicalBatch'],1)
            self.assertEqual(result['milliseconds']['gatewayQueueToBatchStart'],dict(samples=1,p50=8,p95=8,p99=8,max=8))
            self.assertEqual(result['milliseconds']['frameEnqueuedToItemResult']['p99'],16)

    def test_cross_process_intervals_are_opt_in_and_missing_terminals_stay_separate(self):
        with TemporaryDirectory() as tmp:
            p = Path(tmp)
            (p/'volatile-summary.json').write_text(json.dumps({'phases':[dict(startTime=1,endTime=2)]}))
            def row(kind,base,marks):
                spans=[dict(stage=k,startMilliseconds=v,durationMilliseconds=0) for k,v in marks]
                return 'send_path='+json.dumps(dict(segment=kind,processID=kind,operations=['sample'],
                    startedAtUnixMilliseconds=base,startedAtProcessMilliseconds=0,spans=spans))+'\n'
            (p/'gateway-0.log').write_text(row('gateway_rpc_batch',1010,[('rpc_wire_frame_enqueued',1)]))
            (p/'room-core.log').write_text(row('room_rpc_batch',1020,[('receiver_authentication',0)]))
            (p/'gateway-metrics.jsonl').touch()
            self.assertNotIn('noTerminal_frameToCore',summarize(p)['milliseconds'])
            self.assertEqual(summarize(p,colocated=True)['milliseconds']['noTerminal_frameToCore']['p99'],9)
