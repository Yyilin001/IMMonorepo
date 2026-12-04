import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from summarize_v2_volatile_rpc import summarize


class VolatileRPCSummaryTests(unittest.TestCase):
    def test_window_control_joins_exact_attempt_and_keeps_clocks_separate(self):
        with TemporaryDirectory() as tmp:
            p=Path(tmp)
            (p/'volatile-summary.json').write_text(json.dumps(dict(phases=[dict(startTime=1,endTime=2)])))
            (p/'gateway-metrics.jsonl').touch()
            def row(key, start, seg, stage, duration):
                spans=[dict(stage=stage,startMilliseconds=0,durationMilliseconds=duration)]
                if seg=='gateway_window_control':
                    spans += [dict(stage=name,startMilliseconds=at,durationMilliseconds=0) for name,at in (
                        ('rpc_wire_frame_enqueued',2),('rpc_wire_terminal_received',31),('control_grant_observed',39))]
                else:
                    spans.append(dict(stage='control_frame_to_task', startMilliseconds=0, durationMilliseconds=21))
                return 'send_path='+json.dumps(dict(operations=[key],segment=seg,startedAtUnixMilliseconds=start,
                    spans=spans))+'\n'
            (p/'gateway-0.log').write_text(''.join(row(k,1500,'gateway_window_control','control_call_to_verified_grant',40)
                                                   for k in ('ok','absent','duplicate')))
            (p/'room-core.log').write_text(''.join(row(k,2300,'core_window_control','control_reclaim_and_grant',2)
                                                   for k in ('ok','duplicate','duplicate')))
            result=summarize(p)['windowControls']
            self.assertEqual((result['sampledGatewayCalls'],result['matched']),(3,1))
            self.assertEqual(result['milliseconds']['control_reclaim_and_grant']['p99'],2)
            self.assertEqual(result['milliseconds']['control_call_to_verified_grant']['p99'],40)
            self.assertEqual(result['milliseconds']['control_enqueued_to_terminal']['p99'],29)
            self.assertEqual(result['milliseconds']['control_terminal_to_grant']['p99'],8)
            self.assertEqual(result['coreTaskWaitOverHalf'],1)
            self.assertEqual(result['coreTaskWaitSharePercent']['p50'],52.5)

    def test_room_turn_split_requires_a_single_complete_ordered_physical_path(self):
        with TemporaryDirectory() as tmp:
            p=Path(tmp)
            (p/'volatile-summary.json').write_text(json.dumps({'phases':[dict(startTime=1,endTime=2)]}))
            (p/'gateway-metrics.jsonl').touch()
            def row(ops, spans):
                return 'send_path='+json.dumps(dict(segment='room_actor',operations=ops,processID='core',
                    startedAtUnixMilliseconds=1005,startedAtProcessMilliseconds=5,
                    spans=[dict(stage=k,startMilliseconds=a,durationMilliseconds=d) for k,a,d in spans]))+'\n'
            marks=[('room_queue_wait',0,3),('turn_execute_dispatch',3,0),('turn_executor_enter',4,0),
                   ('prepared_batch_enter',5,0),('turn_prepare_closure_enter',5,0),('messaging_prepare_enter',8,0),
                   ('persistence_prepare_enter',8,0),('prepared_batch_ready',10,0),('owner_dispatcher_queue_to_claim',11,5),
                   ('owner_dispatcher_claim_to_worker',16,4),('post_commit_finalization',120,2),('turn_execute_return',125,0)]
            (p/'room-core.log').write_text(row(['a'],marks+[('owner_cross_room_execute',18,22),('owner_write_ready_to_resume',40,3)])+row(['b'],marks[:-1])+row(['c'],marks+[marks[2]])
                +row(['d'],[*marks[:-2],('post_commit_finalization',15,2),marks[-1]])+row(['e','f'],marks))
            result=summarize(p)['singleRoomPhysicalTurns']
            self.assertEqual((result['sampled'],result['complete']),(4,1))
            self.assertEqual(result['totalMilliseconds']['p99'],125)
            self.assertEqual(result['milliseconds']['workerToFinalization']['p99'],100)
            self.assertEqual(result['longestIntervalForTurnsAtLeast100ms'],{'workerToFinalization':1})
            heads=result['successfulCrossRoomGroupHeads']
            self.assertEqual((heads['samples'],heads['longerAfterGroupResult']),(1,1))
            self.assertEqual((heads['workerToGroupResultMs']['p99'],heads['groupResultToFinalizationMs']['p99']),(20,80))
            self.assertEqual(result['dispatchToPreparedMs']['p99'],7)
            prep=result['preparation']
            self.assertEqual((prep['samples'],prep['milliseconds']['closureToMessaging']['p99']), (1,3))
            replies=result['writeReplies']
            self.assertEqual((replies['samples'],replies['workerToResultMs']['p99'],replies['resultToWakeMs']['p99'],
                              replies['wakeToFinalizationMs']['p99']),(1,20,3,77))

    def test_prefix_intersects_part_calls_of_the_same_physical_attempt(self):
        with TemporaryDirectory() as tmp:
            p=Path(tmp)
            (p/'volatile-summary.json').write_text(json.dumps({'phases':[dict(startTime=1,endTime=3)]}))
            (p/'gateway-metrics.jsonl').touch()
            def row(kind,op,ms,duration,spans,pid='core'):
                return 'send_path='+json.dumps(dict(segment=kind,operations=[op],processID=pid,
                    startedAtUnixMilliseconds=1000+ms,startedAtProcessMilliseconds=ms,durationMilliseconds=duration,
                    spans=[dict(stage=k,startMilliseconds=a,durationMilliseconds=d) for k,a,d in spans]))+'\n'
            item=[('item_result_published',1,0),('item_collected',11,0)]
            batch=[('receiver_batch_part_write',7,7)]
            log=row('room_rpc_batch','one',-4,100,batch)+row('room_rpc_item','one',5,12,item)
            log+=row('room_rpc_batch','one',0,100,batch,'other') # cannot match a different clock
            log+=row('room_rpc_batch','two',10,100,batch)*2+row('room_rpc_item','two',15,12,item)
            log+=row('room_rpc_item','outside',1200,12,item)
            (p/'room-core.log').write_text(log)
            result=summarize(p,first_seconds=1)
            self.assertEqual(result['collectorWaitOverlap'],dict(sampled=2,matched=1,publishedDuringEmission=1,
                totalWaitMs=10,overlapMs=4))
            self.assertEqual(result['partCallsPerSampledBatch'],{1:3})
            self.assertEqual(len(result['sampledBoundariesBySecond']),1)

    def test_item_and_room_join_uses_one_operation_attempt_and_one_process_clock(self):
        with TemporaryDirectory() as tmp:
            p = Path(tmp)
            (p/'volatile-summary.json').write_text(json.dumps({'phases':[dict(startTime=1,endTime=2)]}))
            (p/'gateway-metrics.jsonl').touch()
            def row(segment, process, ops, base, marks):
                spans = [dict(stage=name, startMilliseconds=ms, durationMilliseconds=0) for name, ms in marks]
                return 'send_path='+json.dumps(dict(segment=segment, processID=process, operations=ops,
                    startedAtUnixMilliseconds=1900+base, startedAtProcessMilliseconds=base, spans=spans))+'\n'
            item = [('item_task_queued',0),('item_task_started',5),('item_room_resolved',10),
                    ('host_invoke_enter',11),('host_lane_dispatch',12),('lane_submit_enter',100),('lane_admitted',110),
                    ('lane_submit_resumed',185),('host_lane_return',198),('item_room_returned',200),('item_collected',210)]
            turn = [('room_queue_wait',0),('turn_execute_return',50),('lane_finish',52)]
            log = row('room_rpc_item','core',['one'],0,item)
            log += row('room_actor','core',['one'],110,turn)  # completes after the offered window
            log += row('room_actor','other',['one'],20,turn)
            log += row('room_actor','core',['one','two'],20,turn)
            for offset in (0,1):
                log += row('room_rpc_item','core',['overlap'],offset,item)
            log += row('room_actor','core',['overlap'],30,turn)
            direct = [('item_room_resolved',10),('item_result_published',170),('item_result_enqueued',172),('item_collected',180)]
            log += row('room_rpc_item','core',['published'],0,direct)
            log += row('room_actor','core',['published'],110,turn)
            (p/'room-core.log').write_text(log)
            result = summarize(p)
            stages = result['milliseconds']
            self.assertEqual(stages['itemResolvedToRoomQueue']['p99'],100)
            self.assertEqual(stages['itemRoomQueueToExecutionReturn']['p99'],50)
            self.assertEqual(stages['itemExecutionReturnToHostReturn']['p99'],40)
            self.assertEqual(stages['itemReturnToCollection']['p99'],10)
            self.assertEqual(stages['itemPublishToCollection']['p99'],10)
            self.assertEqual(stages['itemPublishToEnqueue']['p99'],2)
            self.assertEqual(stages['itemReadyToCollection']['p99'],8)
            self.assertEqual(stages['itemExecutionReturnToPublish']['p99'],10)
            self.assertEqual(stages['itemExecutionReturnToCollection']['samples'],2)
            self.assertEqual(stages['itemRoomActorHandoff']['p99'],88)
            self.assertEqual(stages['itemTurnReturnToLaneFinish']['p99'],2)
            self.assertEqual(stages['itemLaneFinishToCallerResumption']['p99'],23)
            self.assertEqual(result['counts']['itemMissingOrAmbiguousTurn'],2)
            self.assertNotIn('item_collected',result['sampledBoundariesBySecond'][0])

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
