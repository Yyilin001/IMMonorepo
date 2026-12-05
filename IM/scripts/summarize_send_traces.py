"""Join sampled Gateway, Room RPC and Room execution spans from a benchmark run."""

import argparse
from collections import Counter, defaultdict
import json
import math
from pathlib import Path


def percentiles(values):
    ordered = sorted(values)
    return {
        q: round(ordered[math.ceil(len(ordered) * frac) - 1], 2)
        for q, frac in (("p50", 0.5), ("p95", 0.95), ("p99", 0.99), ("max", 1))
    }


def trace_rows(log):
    decoder = json.JSONDecoder()
    with log.open() as stream:
        for line in stream:
            _, marker, payload = line.partition("send_path=")
            if marker:
                yield decoder.raw_decode(payload)[0]


GATEWAY_BATCH_INTERVALS = (
    ("beforeNIOQueue", "rpc_dispatch_task_enter", "rpc_wire_request_queued"),
    ("nioQueue", "rpc_wire_request_queued", "rpc_wire_event_loop_entered"),
    ("creditAndFrameEnqueue", "rpc_wire_event_loop_entered", "rpc_wire_frame_enqueued"),
    ("frameEnqueueToFirstPartial", "rpc_wire_frame_enqueued", "rpc_wire_first_part_received"),
    ("frameEnqueueToTerminal", "rpc_wire_frame_enqueued", "rpc_wire_terminal_received"),
    ("terminalToSwiftReturn", "rpc_wire_terminal_received", "rpc_remote_return"),
)
CORE_BATCH_INTERVALS = (
    ("dispatchToFirstRoomResult", "receiver_dispatch", "receiver_batch_first_room_result"),
    ("dispatchToLastRoomResult", "receiver_dispatch", "receiver_batch_last_room_result"),
    ("lastRoomToTerminalReady", "receiver_batch_last_room_result", "receiver_result_ready"),
    ("lastRoomToCollectorSettled", "receiver_batch_last_room_result", "receiver_batch_collector_settled"),
    ("collectorSettleToGroupJoin", "receiver_batch_collector_settled", "receiver_batch_group_joined"),
    ("groupJoinToControlResume", "receiver_batch_group_joined", "receiver_batch_control_resumed"),
    ("controlToCallerResume", "receiver_batch_control_resumed", "receiver_batch_caller_resumed"),
    ("callerResumeToResultReady", "receiver_batch_caller_resumed", "receiver_result_ready"),
)


def physical_batch_summary(directory, window):
    """Count each sampled physical attempt once in its process's planned window."""
    start, end = window["startUnixMilliseconds"], window["endUnixMilliseconds"]
    if end <= start:
        raise ValueError("invalid capacity window")
    result = {"window": window}
    for label, logs, segment, intervals, repeated in (
        ("gateway", sorted(directory.glob("gateway-*.log")), "gateway_rpc_batch", GATEWAY_BATCH_INTERVALS, ()),
        ("core", [directory / "room-core.log"], "room_rpc_batch", CORE_BATCH_INTERVALS,
         ("receiver_batch_part_start_wait", "receiver_batch_part_write")),
    ):
        batches = 0
        durations = defaultdict(list)
        if not logs:
            raise FileNotFoundError(f"missing {label} trace logs in {directory}")
        for path in logs:
            for row in trace_rows(path):
                if row["segment"] != segment or not start <= row["startedAtUnixMilliseconds"] < end:
                    continue
                batches += 1
                spans = defaultdict(list)
                for span in row["spans"]:
                    spans[span["stage"]].append(span)
                for name, first, last in intervals:
                    if len(spans[first]) != 1 or len(spans[last]) != 1:
                        continue
                    elapsed = spans[last][0]["startMilliseconds"] - spans[first][0]["startMilliseconds"]
                    if math.isfinite(elapsed) and elapsed >= 0:
                        durations[name].append(elapsed)
                for name in repeated:
                    for span in spans[name]:
                        elapsed = span["durationMilliseconds"]
                        if math.isfinite(elapsed) and elapsed >= 0:
                            durations[name].append(elapsed)
        result[label] = {"logs": len(logs), "batches": batches,
                         "stages": {name: {"samples": len(values), "milliseconds": percentiles(values)}
                                    for name, values in durations.items()}}
    return result


def covered(intervals):
    end = -math.inf
    duration = 0.0
    for start, stop in sorted(intervals):
        duration += max(0, stop - max(start, end))
        end = max(stop, end)
    return duration


SQL_FUTURES = {"owner_begin_future", "owner_write_future", "owner_commit_future", "policy_snapshot_sql_future"}
ROOM_QUEUE_STAGES = ("room_queue_wait", "room_queue_before_consumer_request",
                     "room_consumer_start_wait", "room_queue_after_consumer_start")


def collect_room_queue(spans, counts, durations):
    """Room scheduling can be measured even when a grouped write lacks its own SQL span."""
    boundaries = {}
    for span in spans:
        name = span["stage"]
        if name in ROOM_QUEUE_STAGES:
            if name in boundaries:
                counts["duplicateBoundary"] += 1
                return
            start, duration = span["startMilliseconds"], span["durationMilliseconds"]
            if not math.isfinite(start) or not math.isfinite(duration) or duration < 0:
                counts["inconsistentBoundary"] += 1
                return
            boundaries[name] = (start, duration)
    if len(boundaries) != len(ROOM_QUEUE_STAGES):
        counts["missingBoundary"] += 1
        return
    start, total = boundaries["room_queue_wait"]
    end = start
    for name in ROOM_QUEUE_STAGES[1:]:
        segment_start, elapsed = boundaries[name]
        if not math.isclose(segment_start, end, rel_tol=0, abs_tol=0.001):
            counts["inconsistentBoundary"] += 1
            return
        end = segment_start + elapsed
    if not math.isclose(start + total, end, rel_tol=0, abs_tol=0.001):
        counts["inconsistentBoundary"] += 1
        return
    counts["matched"] += 1
    for name, (_, elapsed) in boundaries.items():
        durations[name].append(elapsed)
    if total >= 50:
        counts["atLeast50ms"] += 1
        if boundaries["room_queue_after_consumer_start"][1] == total:
            counts["atLeast50msEntirelyAfterConsumerStart"] += 1


def collect_send_path(gateway, rpc, counts, durations):
    """All differences use one process's monotonic timeline. Join the Core duration by operation."""
    boundaries = ("directory_cached_dispatch", "peer_cached_enter", "rpc_dispatch_task_enter",
                  "rpc_remote_return", "rpc_dispatch_settle", "rpc_waiter_resumed", "gateway_send_return",
                  "result_ready_to_ack_write")
    spans = {}
    for span in gateway["spans"]:
        stage = span["stage"]
        if stage in boundaries:
            if stage in spans:
                counts["duplicateBoundary"] += 1
                return
            spans[stage] = span
    if len(spans) != len(boundaries):
        counts["missingBoundary"] += 1
        return
    dispatch, enter, sent, returned, settled, resumed, handler, write = (
        spans[key]["startMilliseconds"] for key in boundaries)
    ack = spans["result_ready_to_ack_write"]["durationMilliseconds"]
    core = rpc["durationMilliseconds"]
    total = gateway["durationMilliseconds"]
    times = (dispatch, enter, sent, returned, settled, resumed, handler, write, write + ack, total)
    if (not all(math.isfinite(t) for t in (*times, core)) or dispatch < 0 or core < 0 or
            any(b < a for a, b in zip(times, times[1:])) or returned - sent + 0.001 < core):
        counts["inconsistentBoundary"] += 1
        return
    counts["matched"] += 1
    for key, value in {
        "peerEntryQueue": enter - dispatch,
        "coreExecution": core,
        "rpcReturnToPeerResume": resumed - returned,
        "rpcSettleToPeerResume": resumed - settled,
        "rpcReturnToGatewayHandler": handler - returned,
        "ackWrite": ack,
        "rpcOutsideCore": max(0, returned - sent - core),
        "gatewayTotal": total,
    }.items():
        durations[key].append(value)


def collect_batch_send_path(gateway, core, counts, durations, wire=None):
    gateway_stages = ("rpc_message_batch_queued", "rpc_message_batch_return")
    core_stages = ("receiver_authentication", "receiver_result_ready")
    gateway_marks = [span for span in gateway["spans"] if span["stage"] in gateway_stages]
    core_marks = [span for span in core["spans"] if span["stage"] in core_stages]
    if (tuple(span["stage"] for span in gateway_marks) != gateway_stages or
            tuple(span["stage"] for span in core_marks) != core_stages):
        counts["missingOrRepeatedBoundary"] += 1
        return
    queued, returned = (span["startMilliseconds"] for span in gateway_marks)
    partial = [span["startMilliseconds"] for span in gateway["spans"]
               if span["stage"] == "rpc_message_batch_partial_result"]
    if partial:
        if len(partial) == 1 and queued <= partial[0] <= returned:
            counts["progressiveGatewayResults"] += 1
            durations["gatewayQueueToProgressiveResult"].append(partial[0] - queued)
        else:
            counts["inconsistentBoundary"] += 1
        return
    received, ready = (span["startMilliseconds"] for span in core_marks)
    authentication = core_marks[0]["durationMilliseconds"]
    gateway_elapsed = returned - queued
    core_elapsed = ready - received
    if (not all(math.isfinite(value) for value in (authentication, gateway_elapsed, core_elapsed)) or
            not 0 <= authentication <= core_elapsed <= gateway_elapsed + 0.001):
        counts["inconsistentBoundary"] += 1
        return
    counts["matched"] += 1
    durations["gatewayQueueToResult"].append(gateway_elapsed)
    durations["coreReceiveToResult"].append(core_elapsed)
    durations["coreAuthentication"].append(authentication)
    durations["gatewayQueueToResultOutsideCore"].append(max(0, gateway_elapsed - core_elapsed))

    if wire is None:
        return
    wire_stages = ("rpc_dispatch_task_enter", "rpc_remote_return")
    wire_marks = [span for span in wire["spans"] if span["stage"] in wire_stages]
    if tuple(span["stage"] for span in wire_marks) != wire_stages:
        counts["missingOrRepeatedPhysicalBoundary"] += 1
        return
    sent, replied = (span["startMilliseconds"] for span in wire_marks)
    # Only align monotonic offsets from the same Gateway process. Core
    # contributes an elapsed duration with no shared clock requirement.
    if not gateway.get("processID") or gateway["processID"] != wire.get("processID"):
        counts["differentGatewayProcess"] += 1
        return
    gateway_start = gateway.get("startedAtProcessMilliseconds")
    wire_start = wire.get("startedAtProcessMilliseconds")
    if not all(isinstance(start, (int, float)) and math.isfinite(start) for start in (gateway_start, wire_start)):
        counts["missingProcessTime"] += 1
        return
    offset = wire_start - gateway_start
    before_rpc = offset + sent - queued
    physical = replied - sent
    after_rpc = returned - offset - replied
    parts = (before_rpc, physical - core_elapsed, after_rpc)
    if not all(math.isfinite(value) and value >= -0.001 for value in parts):
        counts["inconsistentPhysicalBoundary"] += 1
        return
    counts["physicalBreakdownMatched"] += 1
    durations["gatewayBeforePhysicalRPC"].append(max(0, before_rpc))
    durations["physicalRPCOutsideCore"].append(max(0, physical - core_elapsed))
    durations["gatewayAfterPhysicalRPC"].append(max(0, after_rpc))


def stage_summary(log, phases):
    """Use the phase of the Gateway receive timestamp. Exclude ambiguous joins from latency percentiles."""
    by_operation = defaultdict(lambda: defaultdict(list))
    for row in trace_rows(log):
        if row["segment"] in ("gateway", "gateway_rpc_batch", "room_rpc", "room_rpc_batch", "room_actor"):
            for op in row["operations"]:
                by_operation[op][row["segment"]].append(row)
    result = {}
    for phase in phases:
        groups = defaultdict(list)
        counts = Counter()
        path_counts = Counter()
        path_durations = defaultdict(list)
        batch_counts = Counter()
        batch_durations = defaultdict(list)
        queue_counts = Counter()
        queue_durations = defaultdict(list)
        for segments in by_operation.values():
            gateways = segments["gateway"]
            attempts = [g for g in gateways
                        if phase["startTime"] <= g["startedAtUnixMilliseconds"] / 1000 < phase["endTime"]]
            if not attempts:
                continue
            counts["sampledGateway"] += len(attempts)
            if len(gateways) != 1:
                counts["ambiguousGatewayAttempts"] += len(attempts)
                applicable_counts = batch_counts if segments["room_rpc_batch"] else path_counts
                applicable_counts["ambiguousGatewayAttempts"] += len(attempts)
                continue
            gateway = attempts[0]
            batches = segments["room_rpc_batch"]
            if batches:
                if len(batches) == 1:
                    wire = segments["gateway_rpc_batch"]
                    if len(wire) > 1:
                        batch_counts["repeatedGatewayRPCBatches"] += 1
                    collect_batch_send_path(gateway, batches[0], batch_counts, batch_durations,
                                            wire=wire[0] if len(wire) == 1 else None)
                    if len(segments["room_actor"]) == 1:
                        collect_room_queue(segments["room_actor"][0]["spans"], queue_counts, queue_durations)
                else:
                    batch_counts["repeatedCoreBatches"] += 1
                continue
            if len(segments["room_rpc"]) == 1:
                collect_send_path(gateway, segments["room_rpc"][0], path_counts, path_durations)
            else:
                path_counts["missingOrRepeatedRPC"] += 1
            if len(segments["room_rpc"]) != 1 or len(segments["room_actor"]) != 1:
                counts["missingOrRepeatedSegment"] += 1
                continue
            rpc, actor = segments["room_rpc"][0], segments["room_actor"][0]
            collect_room_queue(actor["spans"], queue_counts, queue_durations)
            markers = defaultdict(list)
            for span in gateway["spans"]:
                markers[span["stage"]].append(span["startMilliseconds"])
            starts, ends = markers["rpc_transport_dispatch"], markers["rpc_transport_return"]
            if len(starts) != len(ends) or not ends:
                counts["missingRPCBoundary"] += 1
                continue
            transport = covered(zip(starts, ends))
            if not any(s["stage"] == "owner_write_future" for s in actor["spans"]):
                counts["missingWriteFuture"] += 1
                continue
            database = covered((s["startMilliseconds"], s["startMilliseconds"] + s["durationMilliseconds"])
                               for s in actor["spans"] if s["stage"] in SQL_FUTURES)
            core = rpc["durationMilliseconds"]
            total = gateway["durationMilliseconds"]
            values = {"gatewayLocal": total - transport, "rpcTransportResidual": transport - core,
                      "coreExcludingSQL": core - database, "postgresRoundTrips": database,
                      "coreIncludingSQL": core, "gatewayIncludingRPC": total}
            if min(values.values()) < -0.1:
                counts["inconsistentBoundary"] += 1
                continue
            counts["matched"] += 1
            for name, value in values.items():
                groups[name].append(value)
            for name in ("owner_ready_wait", "owner_write_future", "room_queue_wait", "permission_preparation",
                         "policy_snapshot_sql_future"):
                groups[name].append(sum(s["durationMilliseconds"] for s in actor["spans"] if s["stage"] == name))
        result[phase["name"]] = {
            "counts": dict(counts),
            "milliseconds": {name: percentiles(values) for name, values in groups.items()},
            "sendPath": {
                "counts": dict(path_counts),
                "milliseconds": {name: percentiles(values) for name, values in path_durations.items()},
            },
            "batchedSendPath": {
                "counts": dict(batch_counts),
                "milliseconds": {name: percentiles(values) for name, values in batch_durations.items()},
            },
            "roomQueue": {
                "counts": dict(queue_counts),
                "milliseconds": {name: percentiles(values) for name, values in queue_durations.items()},
            },
        }
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    directory = parser.parse_args().directory
    barrier = directory / "scenario-start-barrier.json"
    if barrier.is_file() and "capacityWindow" in (scenario := json.loads(barrier.read_text())):
        summary = physical_batch_summary(directory, scenario["capacityWindow"])
    else:
        phases = json.loads((directory / "result.json").read_text())["phases"]
        summary = stage_summary(directory / "send-traces.log", phases)
    print(json.dumps(summary, indent=2))
