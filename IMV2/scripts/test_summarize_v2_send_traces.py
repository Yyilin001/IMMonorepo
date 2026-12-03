import json
import tempfile
import unittest
from collections import Counter, defaultdict
from pathlib import Path

from summarize_v2_send_traces import (
    collect_batch_send_path, collect_room_queue, collect_send_path, physical_batch_summary, stage_summary,
)


def span(name, start, duration):
    return {"stage": name, "startMilliseconds": start, "durationMilliseconds": duration}


def queue_spans():
    return [
        span("room_queue_wait", -60, 60),
        span("room_queue_before_consumer_request", -60, 0),
        span("room_consumer_start_wait", -60, 0),
        span("room_queue_after_consumer_start", -60, 60),
    ]


class SendPathSummaryTests(unittest.TestCase):
    def test_physical_batches_use_the_planned_window_without_weighting_operations(self):
        window = {"startUnixMilliseconds": 1000, "endUnixMilliseconds": 1100}
        wire = dict(segment="gateway_rpc_batch", startedAtUnixMilliseconds=1000, operations=["a", "b"],
                    spans=[span("rpc_wire_frame_enqueued", 3, 0), span("rpc_wire_first_part_received", 6, 0),
                           span("rpc_wire_terminal_received", 9, 0)])
        core = dict(segment="room_rpc_batch", startedAtUnixMilliseconds=1099, operations=["a", "b"],
                    spans=[span("receiver_batch_last_room_result", 5, 0), span("receiver_result_ready", 12, 0),
                           span("receiver_batch_part_write", 1, 2), span("receiver_batch_part_write", 4, 3)])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def write(name, rows):
                (root / name).write_text("".join("send_path=" + json.dumps(row) + "\n" for row in rows))
            write("gateway-0.log", [wire, {**wire, "startedAtUnixMilliseconds": 1100}])
            write("gateway-1.log", [{**wire, "spans": wire["spans"] + [span("rpc_wire_terminal_received", 15, 0)]}])
            write("room-core.log", [core, {**core, "startedAtUnixMilliseconds": 999}])
            report = physical_batch_summary(root, window)
        self.assertEqual(report["gateway"]["batches"], 2)
        self.assertEqual(report["gateway"]["stages"]["frameEnqueueToTerminal"]["samples"], 1)
        self.assertEqual(report["gateway"]["stages"]["frameEnqueueToFirstPartial"]["samples"], 2)
        self.assertEqual(report["core"]["batches"], 1)
        stages = report["core"]["stages"]
        self.assertEqual(stages["lastRoomToTerminalReady"]["milliseconds"]["p99"], 7)
        self.assertEqual(stages["receiver_batch_part_write"]["samples"], 2)

    def test_matched_boundaries_and_ambiguous_calls(self):
        marks = [span(name, t, 0) for name, t in (
            ("directory_cached_dispatch", 1), ("peer_cached_enter", 11), ("rpc_dispatch_task_enter", 15),
            ("rpc_remote_return", 50), ("rpc_dispatch_settle", 51), ("rpc_waiter_resumed", 59),
            ("gateway_send_return", 62))]
        ack = span("result_ready_to_ack_write", 63, 4)
        for spans, core, expected in ((marks + [ack], 30, "matched"), (marks, 30, "missingBoundary"),
                                     (marks + [ack, ack], 30, "duplicateBoundary"),
                                     (marks + [ack], 40, "inconsistentBoundary")):
            with self.subTest(expected=expected):
                counts, groups = Counter(), defaultdict(list)
                collect_send_path({"spans": spans, "durationMilliseconds": 70},
                                  {"durationMilliseconds": core}, counts, groups)
                self.assertEqual(counts, {expected: 1})
                if expected == "matched":
                    self.assertEqual(groups, {"peerEntryQueue": [10], "coreExecution": [30],
                        "rpcReturnToPeerResume": [9], "rpcSettleToPeerResume": [8],
                        "rpcReturnToGatewayHandler": [12],
                        "ackWrite": [4], "rpcOutsideCore": [5], "gatewayTotal": [70]})
                else:
                    self.assertEqual(groups, {})

    def test_batch_uses_elapsed_times_and_excludes_ambiguous_joins(self):
        gateway = {"operations": ["one"], "startedAtUnixMilliseconds": 1000, "segment": "gateway",
                   "spans": [span("rpc_message_batch_queued", 10, 0), span("rpc_message_batch_return", 55, 0)]}
        core = {"operations": ["one", "two"], "startedAtUnixMilliseconds": 9000, "segment": "room_rpc_batch",
                "spans": [span("receiver_authentication", 0, 3), span("receiver_result_ready", 30, 0)]}
        phase = {"name": "send", "startTime": 1, "endTime": 2}
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "send.log"
            examples = (
                ([gateway, core], "matched"),
                ([gateway, gateway, core], "ambiguousGatewayAttempts"),
                ([gateway, core, core], "repeatedCoreBatches"),
                ([gateway, {**core, "spans": core["spans"][:1]}], "missingOrRepeatedBoundary"),
                ([gateway, {**core, "spans": core["spans"][:1] +
                          [span("receiver_result_ready", 80, 0)]}], "inconsistentBoundary"),
            )
            for records, reason in examples:
                with self.subTest(reason=reason):
                    log.write_text("".join("send_path=" + json.dumps(row) + "\n" for row in records))
                    batch = stage_summary(log, [phase])["send"]["batchedSendPath"]
                    self.assertEqual(batch["counts"], {reason: 2 if reason == "ambiguousGatewayAttempts" else 1})
                    if reason == "matched":
                        self.assertEqual({key: value["p99"] for key, value in batch["milliseconds"].items()},
                                         {"gatewayQueueToResult": 45, "coreReceiveToResult": 30,
                                          "coreAuthentication": 3, "gatewayQueueToResultOutsideCore": 15})
                    else:
                        self.assertFalse(batch["milliseconds"])

    def test_batch_physical_boundaries_use_one_gateway_monotonic_clock(self):
        gateway = {"operations": ["one"], "startedAtUnixMilliseconds": 1000, "segment": "gateway",
                   "processID": "gateway-a", "startedAtProcessMilliseconds": 100,
                   "spans": [span("rpc_message_batch_queued", 10, 0), span("rpc_message_batch_return", 55, 0)]}
        core = {"operations": ["one"], "startedAtUnixMilliseconds": 7000, "segment": "room_rpc_batch",
                "spans": [span("receiver_authentication", 0, 3), span("receiver_result_ready", 30, 0)]}
        wire = {"operations": ["one"], "startedAtUnixMilliseconds": 9030, "segment": "gateway_rpc_batch",
                "processID": "gateway-a", "startedAtProcessMilliseconds": 115,
                "spans": [span("rpc_dispatch_task_enter", 2, 0), span("rpc_remote_return", 37, 0)]}
        phase = {"name": "send", "startTime": 1, "endTime": 2}
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "send.log"
            for process in ("gateway-a", "gateway-b"):
                with self.subTest(process=process):
                    records = [gateway, core, {**wire, "processID": process}]
                    log.write_text("".join("send_path=" + json.dumps(row) + "\n" for row in records))
                    batch = stage_summary(log, [phase])["send"]["batchedSendPath"]
                    self.assertEqual(batch["counts"]["matched"], 1)
                    if process == "gateway-a":
                        self.assertEqual(batch["counts"]["physicalBreakdownMatched"], 1)
                        stats = batch["milliseconds"]
                        self.assertEqual(stats["gatewayBeforePhysicalRPC"]["p50"], 7)
                        self.assertEqual(stats["physicalRPCOutsideCore"]["p50"], 5)
                        self.assertEqual(stats["gatewayAfterPhysicalRPC"]["p50"], 3)
                    else:
                        self.assertEqual(batch["counts"]["differentGatewayProcess"], 1)
                        self.assertNotIn("physicalRPCOutsideCore", batch["milliseconds"])

    def test_progressive_ack_is_independent_of_final_batch_ready(self):
        gateway = {"spans": [span("rpc_message_batch_queued", 10, 0),
                             span("rpc_message_batch_partial_result", 32, 0),
                             span("rpc_message_batch_return", 35, 0)]}
        core = {"spans": [span("receiver_authentication", 0, 3), span("receiver_result_ready", 80, 0)]}
        counts, groups = Counter(), defaultdict(list)
        collect_batch_send_path(gateway, core, counts, groups)
        self.assertEqual(counts, {"progressiveGatewayResults": 1})
        self.assertEqual(groups, {"gatewayQueueToProgressiveResult": [22]})


class RoomQueueSummaryTests(unittest.TestCase):
    def test_grouped_send_without_individual_write_span_still_measures_room_queue(self):
        def record(segment, spans):
            return {"operations": ["op"], "startedAtUnixMilliseconds": 1000,
                    "durationMilliseconds": 80, "segment": segment, "spans": spans}

        records = [
            record("gateway", [span("rpc_transport_dispatch", 0, 0), span("rpc_transport_return", 80, 0)]),
            record("room_rpc", []), record("room_actor", queue_spans()),
        ]
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "send.log"
            log.write_text("".join("send_path=" + json.dumps(row) + "\n" for row in records))
            phase = {"name": "send", "startTime": 1, "endTime": 2}
            result = stage_summary(log, [phase])["send"]
            self.assertEqual(result["counts"]["missingWriteFuture"], 1)
            self.assertEqual(result["milliseconds"], {})
            queue = result["roomQueue"]
            self.assertEqual(queue["counts"],
                             {"matched": 1, "atLeast50ms": 1, "atLeast50msEntirelyAfterConsumerStart": 1})
            self.assertEqual(queue["milliseconds"]["room_queue_wait"]["p99"], 60)
            with log.open("a") as out:
                out.write("send_path=" + json.dumps(records[0]) + "\n")
            self.assertEqual(stage_summary(log, [phase])["send"]["roomQueue"]["milliseconds"], {})

    def test_invalid_queue_partition_is_excluded(self):
        spans = queue_spans()
        for invalid, reason in (
            (spans[:-1], "missingBoundary"),
            (spans + [spans[-1]], "duplicateBoundary"),
            (spans[:-1] + [span("room_queue_after_consumer_start", -59, 60)], "inconsistentBoundary"),
        ):
            with self.subTest(reason=reason):
                counts, durations = Counter(), defaultdict(list)
                collect_room_queue(invalid, counts, durations)
                self.assertEqual(counts, {reason: 1})
                self.assertEqual(durations, {})

    def test_slow_send_with_startup_wait_is_counted_separately(self):
        spans = queue_spans()
        spans[2:] = [span("room_consumer_start_wait", -60, 20),
                     span("room_queue_after_consumer_start", -40, 40)]
        counts, durations = Counter(), defaultdict(list)
        collect_room_queue(spans, counts, durations)
        self.assertEqual(counts, {"matched": 1, "atLeast50ms": 1})
        self.assertEqual(durations["room_queue_after_consumer_start"], [40])


if __name__ == "__main__":
    unittest.main()
