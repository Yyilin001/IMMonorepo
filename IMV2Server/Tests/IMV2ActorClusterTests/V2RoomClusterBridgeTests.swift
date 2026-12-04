import Crypto
import IMActorSystem
import Foundation
import Synchronization
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2Core
import NIOCore
import Testing
@testable import IMV2ActorCluster

@Suite("Room Cluster bridge authenticates native distributed exchanges", .serialized)
struct V2RoomClusterBridgeTests {
    @Test("batch cancellation withdraws queued registrations on either side of cancellation")
    func batchReplyWithdrawalRace() async throws {
        let withdrawals = Mutex<[Int]>([]), finished = Mutex<[Int]>([])
        let replies = V2RoomBatchReplies(count: 3, settled: { i in finished.withLock { $0.append(i) } }, trace: nil)
        replies.registerWithdrawal({ withdrawals.withLock { $0.append(0) } }, for: 0)
        replies.publish(1, .failure(.outcomeUnknown), trace: nil)
        replies.cancelQueued()
        replies.registerWithdrawal({ withdrawals.withLock { $0.append(1) } }, for: 1)
        replies.registerWithdrawal({ withdrawals.withLock { $0.append(2) } }, for: 2)
        replies.cancelQueued()
        #expect(withdrawals.withLock { $0.sorted() } == [0, 2])
        let first = await replies.next()
        #expect(!first.finished && first.items.map(\.reply.index) == [1])
        for index in [0, 2] { replies.publish(index, .failure(.notAccepted(.cancelled)), trace: nil) }
        let last = await replies.next()
        #expect(last.finished && last.items.map(\.reply.index) == [0, 2])
        #expect(finished.withLock { $0.sorted() } == [0, 1, 2])
    }

    @Test("Recovery keeps its own per-peer capacity")
    func recoveryAdmission() throws {
        let a = try V2ActorServiceID("gateway-a"), b = try V2ActorServiceID("gateway-b")
        var admission = V2RoomRecoveryAdmission()
        #expect(admission.acquire(a) == true)
        #expect(admission.acquire(a) == true)
        #expect(admission.acquire(a) == false)
        #expect(admission.acquire(b) == true)
        admission.release(a)
        #expect(admission.acquire(a) == true)
    }

    @Test("Gateway receives every signed receipt while TCP batch terminals are held for 500 ms")
    func messageBatchAcrossTCP() async throws {
        let count = V2RoomMessageBatchItem.maximumCount
        let terminalGate = RestoreGate()
        let fixture = try await Fixture(maximumInboundRequests: 64, maximumActiveRooms: count,
            messageReceipts: true, maximumActivationWaitersPerHost: 64, batchTerminalGate: terminalGate)
        let remote = try await makeBridgeSystem("v2-message-batch-caller")
        let caller = V2RoomClusterClient(system: remote, signer: fixture.client,
            trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        var failure: (any Error)?
        do {
            try await caller.register(.init(identity: fixture.identity, endpointID: fixture.endpoint.id,
                address: "127.0.0.1", port: fixture.port, accessibleShardIDs: [fixture.owner.shardID],
                availableRooms: count, isHealthy: true))
            let proxy = try V2RoomHostEndpoint.resolve(id: fixture.endpoint.id, using: remote)
            let invalid = V2ActorSignedPacket(signerID: fixture.client.serviceID, body: Data(), signature: Data())
            await #expect(throws: V2ActorAuthenticationError.self) { try await proxy.submitMessageBatch(invalid) }
            await #expect(throws: V2ActorAuthenticationError.self) { try await proxy.updateSendWindow(invalid) }
            #expect(await fixture.executionCount.snapshot() == 0)

            var requests: [V2RoomMessageBatchItem] = []
            for index in 0..<count {
                let room = RoomID(uuid: UUID())
                let operation = try V2MessageSendOperationCommand(command: .init(roomID: room,
                    senderUserID: .init(uuid: UUID()), clientMessageID: .init(uuid: UUID()),
                    text: index == 0 ? "denied" : "accepted", limits: .init(maxUTF8Bytes: 64)),
                    firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
                requests.append(.init(operation: operation))
            }
            let before = await caller.callMetricsSnapshot()
            let batchTraces = Mutex<[V2SendPathTrace.Snapshot]>([])
            V2SendPathTrace.installSink { snapshot in
                if ["room_rpc_batch", "gateway_rpc_batch", "room_rpc_item", "gateway_window_control", "core_window_control"].contains(snapshot.segment) {
                    batchTraces.withLock { $0.append(snapshot) }
                }
            }
            defer { V2SendPathTrace.installSink(nil) }
            try await withThrowingTaskGroup(of: V2MessageSendOperationReceipt.self) { group in
                for item in requests {
                    group.addTask {
                        let result = try await caller.commands(core: fixture.identity.hostID).call(item.request,
                            principal: .user(item.operation.command.senderUserID), deadline: .now + .seconds(5))
                        guard case .messaging(.sendOperation(.receipt(let receipt))) = result,
                              try receipt.validates(identity: item.operation.identity, fingerprint: item.operation.fingerprint) else {
                            throw V2ActorAuthenticationError.invalidRequest
                        }
                        return receipt
                    }
                }
                var rejected = 0, accepted = 0
                for try await receipt in group {
                    switch receipt.outcome {
                    case .accepted: accepted += 1
                    case .rejected(.permissionDenied): rejected += 1
                    case .rejected: Issue.record("unexpected rejection")
                    }
                }
                #expect(accepted == count - 1 && rejected == 1)
            }
            let after = await caller.callMetricsSnapshot()
            #expect(after.remoteSendDispatches - before.remoteSendDispatches < UInt64(count))
            let physical = Int(after.remoteMessageBatches - before.remoteMessageBatches)
            try #require(physical > 0)
            try await terminalGate.waitForEntry()
            try await Task.sleep(for: .milliseconds(500))
            #expect(await caller.dispatchedCallCount() == physical)
            #expect(remote.transportMetrics?.pendingCalls == physical)
            #expect(fixture.system.transportMetrics?.executingCalls == physical)
            #expect(fixture.system.transportMetrics?.writingBytes == 0)
            await terminalGate.openAndRemainOpen()
            try await waitUntil {
                batchTraces.withLock { $0.filter { $0.segment == "gateway_rpc_batch" }.count == physical }
            }
            let operations = try Set(requests.map { try $0.operation.identity.operation.rawOperationID })
            let traces = batchTraces.withLock { $0 }
            let window = try #require(traces.first { $0.segment == "gateway_window_control" && $0.spans.contains { $0.stage == "control_grant_observed" } })
            let control = try #require(traces.first { $0.segment == "core_window_control" && $0.operations == window.operations })
            #expect(Set(control.spans.map(\.stage)).isSuperset(of: ["control_frame_to_task", "control_task_to_service", "control_reclaim_and_grant"]))
            #expect(Set(window.spans.map(\.stage)).isSuperset(of: ["rpc_wire_request_queued", "rpc_wire_terminal_received", "control_grant_observed"]))
            let coreTraces = traces.filter { $0.segment == "room_rpc_batch" }
            let gatewayTraces = traces.filter { $0.segment == "gateway_rpc_batch" }
            let itemTraces = traces.filter { $0.segment == "room_rpc_item" }
            #expect(itemTraces.count == coreTraces.count)
            for itemTrace in itemTraces {
                let id = try #require(itemTrace.operations.first)
                #expect(coreTraces.filter { $0.operations.contains(id) }.count == 1)
                #expect(itemTrace.spans.map(\.stage) == ["item_task_queued", "item_task_started", "item_room_resolved",
                    "host_invoke_enter", "host_lane_dispatch", "lane_submit_enter", "lane_admitted",
                    "item_result_published", "item_result_enqueued", "item_collected"])
            }
            #expect(!coreTraces.isEmpty)
            #expect(Set(coreTraces.map(\.operations)) == Set(gatewayTraces.map(\.operations)))
            for trace in coreTraces {
                #expect(trace.operations.count > 1)
                #expect(Set(trace.operations).isSubset(of: operations))
                let segments = ["receiver_task_to_envelope", "receiver_envelope_to_invocation",
                    "receiver_invocation_to_argument", "receiver_argument_decode", "receiver_argument_to_endpoint"]
                let arrivalStages = ["receiver_decoded_frame_to_auth", "receiver_frame_to_task"] + segments +
                    ["receiver_task_to_endpoint", "receiver_endpoint_to_auth", "receiver_authentication"]
                let frameWait = try #require(trace.spans.first { $0.stage == "receiver_frame_to_task" })
                let workerWait = try #require(trace.spans.first { $0.stage == "receiver_message_worker_wait" })
                #expect(frameWait.durationMilliseconds == workerWait.durationMilliseconds)
                let detailed = trace.spans.filter { segments.contains($0.stage) }
                let whole = try #require(trace.spans.first { $0.stage == "receiver_task_to_endpoint" })
                #expect(detailed.allSatisfy { $0.durationMilliseconds >= 0 })
                #expect(abs(detailed.reduce(0) { $0 + $1.durationMilliseconds } - whole.durationMilliseconds) < 0.001)
                #expect(trace.spans.prefix(arrivalStages.count).map(\.stage) == arrivalStages)
                let attempts = trace.spans.filter { $0.stage == "receiver_batch_part_write" }
                #expect(!attempts.isEmpty)
                #expect(trace.spans.filter { $0.stage == "receiver_part_inline_admission" }.count == attempts.count)
                #expect(!trace.spans.contains { $0.stage == "receiver_part_submit_to_loop" })
                #expect(trace.spans.last { $0.stage != "receiver_part_loop_to_write_complete" }?.stage == "receiver_result_ready")
                let results = trace.spans.filter {
                    $0.stage == "receiver_batch_first_room_result" || $0.stage == "receiver_batch_last_room_result"
                }
                #expect(results.map(\.stage) == ["receiver_batch_first_room_result", "receiver_batch_last_room_result"])
            }
            for trace in gatewayTraces {
                let boundaries = trace.spans.filter { $0.stage == "rpc_dispatch_task_enter" || $0.stage == "rpc_remote_return" }
                #expect(boundaries.map(\.stage) == ["rpc_dispatch_task_enter", "rpc_remote_return"])
                let required = ["rpc_wire_request_queued", "rpc_wire_event_loop_entered",
                    "rpc_wire_frame_enqueued", "rpc_wire_terminal_received"]
                let wire = trace.spans.filter { required.contains($0.stage) }
                #expect(wire.map(\.stage) == required)
            }
            #expect(await fixture.executionCount.snapshot() == count)
        } catch { failure = error }
        await terminalGate.openAndRemainOpen()
        #expect(await caller.quiesce(deadline: .now + .seconds(3)))
        #expect((await fixture.host.drain(deadline: .now + .seconds(3))).completed)
        await fixture.inbound.stop()
        try await remote.shutdown()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("TCP flushes two sparse committed batch receipts while another room still holds the call",
          arguments: [false, true])
    func messageBatchRepliesBeforeSlowRoomSettles(cancelAfterReceipt: Bool) async throws {
        let gate = RestoreGate()
        let slowRoom = RoomID(uuid: UUID())
        let fixture = try await Fixture(executeGate: gate, maximumInboundRequests: 64,
            maximumActiveRooms: 3, executeGateRoom: slowRoom, messageReceipts: true)
        let remote = try await makeBridgeSystem("v2-progressive-receipt-caller")
        var active: Task<V2ActorSignedPacket, any Error>?
        var failure: (any Error)?
        do {
            let endpoint = try V2RoomHostEndpoint.resolve(id: fixture.endpoint.id, using: remote)
            var items: [V2RoomMessageBatchItem] = []
            for room in [slowRoom, fixture.room, RoomID(uuid: UUID())] {
                let activation = try await fixture.host.activate(roomID: room, owner: fixture.owner,
                    deadline: .now + .seconds(3))
                guard case .ready(let token) = activation else { throw V2ActorAuthenticationError.invalidConfiguration }
                let operation = try V2MessageSendOperationCommand(command: .init(roomID: room,
                    senderUserID: .init(uuid: UUID()), clientMessageID: .init(uuid: UUID()),
                    text: "accepted", limits: .init(maxUTF8Bytes: 64)),
                    firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
                items.append(.init(operation: operation))
            }
            let grant = try await fixture.open()
            let call = try await fixture.claimedBatch(grant: grant, items: items)
            let packet = try fixture.client.sign(call, maximumBytes: 65_536)
            let received = Mutex<[V2RoomMessageBatchReplyItem]>([])
            let executing = Task {
                try await IMReplyParts.withReceiver({ bytes in
                    var bytes = bytes
                    let signed = try V2ActorSignedPacket.decodeWire(from: &bytes)
                    try bytes.imRequireEnd()
                    let reply = try fixture.trust.verifyReply(signed, for: call, maximumBytes: 262_144)
                    guard case .messageBatch(let items) = reply else { throw V2ActorAuthenticationError.invalidRequest }
                    received.withLock { $0.append(contentsOf: items) }
                }) { try await endpoint.submitMessageBatch(packet) }
            }
            active = executing
            try await waitUntil { received.withLock { $0.count >= 2 } }
            let receipts = received.withLock { $0 }
            try #require(receipts.count == 2 && Set(receipts.map(\.index)) == [1, 2])
            for item in receipts {
                guard case .result(.messaging(.sendOperation(.receipt(let receipt)))) = item.outcome else {
                    throw V2ActorAuthenticationError.invalidRequest
                }
                let operation = items[item.index].operation
                #expect(try receipt.validates(identity: operation.identity, fingerprint: operation.fingerprint))
            }
            #expect(await fixture.executionCount.snapshot() == 2)
            #expect(fixture.inbound.inFlightRequestCount() == 1)

            if cancelAfterReceipt {
                executing.cancel()
                do {
                    _ = try await executing.value
                    Issue.record("cancelled streaming call completed while its room was held")
                } catch {
                    #expect(error is CancellationError || error as? IMActorError == .cancelled)
                }
                #expect(received.withLock { $0.map(\.index) } == receipts.map(\.index))
            } else {
                await gate.openAndRemainOpen()
                let final = try fixture.trust.verifyReply(await executing.value, for: call, maximumBytes: 262_144)
                guard case .messageBatch(let remaining) = final else { throw V2ActorAuthenticationError.invalidRequest }
                #expect(remaining.isEmpty)
                let all = received.withLock { $0 }
                #expect(all.map(\.index) == receipts.map(\.index) + [0])
                guard case .result(.messaging(.sendOperation(.receipt(let tail)))) = all.last?.outcome else {
                    throw V2ActorAuthenticationError.invalidRequest
                }
                #expect(try tail.validates(identity: items[0].operation.identity, fingerprint: items[0].operation.fingerprint))
                #expect(await fixture.executionCount.snapshot() == 3)
            }
        } catch { failure = error }
        await gate.openAndRemainOpen()
        _ = await active?.result
        #expect((await fixture.host.drain(deadline: .now + .seconds(3))).completed)
        await fixture.inbound.stop()
        try await remote.shutdown()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("a physical batch returns 32 independently completed signed parts before its terminal")
    func fullBatchSparseReceiptsAcrossTCP() async throws {
        let count = V2RoomMessageBatchItem.maximumCount
        let roomGate = RestoreGate(), terminalGate = RestoreGate()
        let fixture = try await Fixture(executeGate: roomGate, maximumInboundRequests: count * 2,
            maximumActiveRooms: count, messageReceipts: true,
            maximumActivationWaitersPerHost: count, batchTerminalGate: terminalGate)
        let remote = try await makeBridgeSystem("all-sparse-receipts")
        var task: Task<V2ActorSignedPacket, any Error>?
        var failure: (any Error)?
        do {
            let endpoint = try V2RoomHostEndpoint.resolve(id: fixture.endpoint.id, using: remote)
            let items = try (0..<count).map { _ in
                let command = try V2SendMessageCommand(roomID: RoomID(uuid: UUID()),
                    senderUserID: .init(uuid: UUID()), clientMessageID: .init(uuid: UUID()), text: "accepted",
                    limits: .init(maxUTF8Bytes: 64))
                return V2RoomMessageBatchItem(operation: try V2MessageSendOperationCommand(command: command,
                    firstSubmissionDeadlineMilliseconds: 1_900_000_000_000))
            }
            let call = try await fixture.claimedBatch(grant: fixture.open(), items: items)
            let packet = try fixture.client.sign(call, maximumBytes: 65_536)
            let delivered = Mutex<Set<Int>>([])
            let running = Task {
                try await IMReplyParts.withReceiver({ bytes in
                    var bytes = bytes
                    let signed = try V2ActorSignedPacket.decodeWire(from: &bytes)
                    try bytes.imRequireEnd()
                    guard case .messageBatch(let part) = try fixture.trust.verifyReply(signed, for: call, maximumBytes: 262_144),
                          part.count == 1, let item = part.first, items.indices.contains(item.index),
                          case .result(.messaging(.sendOperation(.receipt(let receipt)))) = item.outcome,
                          try receipt.validates(identity: items[item.index].operation.identity, fingerprint: items[item.index].operation.fingerprint),
                          delivered.withLock({ $0.insert(item.index).inserted }) else { throw V2ActorAuthenticationError.invalidRequest }
                }) { try await endpoint.submitMessageBatch(packet) }
            }
            task = running
            try await waitUntil { await roomGate.parked == count }
            for n in 1...count {
                await roomGate.open()
                try await waitUntil { delivered.withLock { $0.count == n } }
            }
            try await terminalGate.waitForEntry()
            #expect(remote.transportMetrics?.pendingCalls == 1)
            await terminalGate.openAndRemainOpen()
            guard case .messageBatch(let tail) = try fixture.trust.verifyReply(await running.value, for: call,
                maximumBytes: 262_144) else { throw V2ActorAuthenticationError.invalidRequest }
            #expect(tail.isEmpty)
        } catch { failure = error }
        await roomGate.openAndRemainOpen()
        await terminalGate.openAndRemainOpen()
        if let task { _ = await task.result }
        _ = await fixture.host.drain(deadline: .now + .seconds(3))
        await fixture.inbound.stop()
        try await remote.shutdown()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("a failed first or last part leaves exactly the unsent results for the terminal", arguments: [false, true])
    func failedMessageBatchPartRetainsResults(failTail: Bool) async throws {
        let roomGate = RestoreGate(), partGate = RestoreGate()
        let slowRoom = RoomID(uuid: UUID())
        let fixture = try await Fixture(executeGate: roomGate, maximumInboundRequests: 64,
            maximumActiveRooms: 3, executeGateRoom: slowRoom, messageReceipts: true)
        var active: Task<V2ActorSignedPacket, any Error>?
        var failure: (any Error)?
        do {
            var items: [V2RoomMessageBatchItem] = []
            for room in [slowRoom, fixture.room, RoomID(uuid: UUID())] {
                let activation = try await fixture.host.activate(roomID: room, owner: fixture.owner,
                    deadline: .now + .seconds(3))
                guard case .ready(let token) = activation else { throw V2ActorAuthenticationError.invalidConfiguration }
                let operation = try V2MessageSendOperationCommand(command: .init(roomID: room,
                    senderUserID: .init(uuid: UUID()), clientMessageID: .init(uuid: UUID()),
                    text: "accepted", limits: .init(maxUTF8Bytes: 64)),
                    firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
                items.append(.init(operation: operation))
            }
            let grant = try await fixture.open()
            let call = try await fixture.claimedBatch(grant: grant, items: items)
            let packet = try fixture.client.sign(call, maximumBytes: 65_536)
            let attempts = Mutex(0)
            let delivered = Mutex<[V2RoomMessageBatchReplyItem]>([])
            let finished = Mutex(false)
            let executing = Task {
                defer { finished.withLock { $0 = true } }
                return try await IMReplyParts.$send.withValue(.init { bytes, _ in
                    var bytes = bytes
                    let signed = try V2ActorSignedPacket.decodeWire(from: &bytes)
                    try bytes.imRequireEnd()
                    let reply = try fixture.trust.verifyReply(signed, for: call, maximumBytes: 262_144)
                    guard case .messageBatch(let part) = reply else { throw V2ActorAuthenticationError.invalidRequest }
                    if failTail && !part.contains(where: { $0.index == 0 }) {
                        delivered.withLock { $0.append(contentsOf: part) }
                        return
                    }
                    attempts.withLock { $0 += 1 }
                    await partGate.wait()
                    throw IMActorError.overloaded
                }) { try await fixture.endpoint.submitMessageBatch(packet) }
            }
            active = executing
            if failTail {
                try await waitUntil { delivered.withLock { $0.count == 2 } }
            } else {
                try await partGate.waitForEntry()
            }
            await roomGate.openAndRemainOpen()
            try await waitUntil { await fixture.executionCount.snapshot() == 3 }
            try await partGate.waitForEntry()
            #expect(!finished.withLock { $0 })
            await partGate.openAndRemainOpen()
            let reply = try fixture.trust.verifyReply(await executing.value, for: call, maximumBytes: 262_144)
            guard case .messageBatch(let remaining) = reply else { throw V2ActorAuthenticationError.invalidRequest }
            #expect(attempts.withLock { $0 } == 1)
            #expect(remaining.map(\.index).sorted() == (failTail ? [0] : [0, 1, 2]))
            let all = delivered.withLock { $0 } + remaining
            #expect(all.map(\.index).sorted() == [0, 1, 2])
            for item in all {
                guard items.indices.contains(item.index),
                      case .result(.messaging(.sendOperation(.receipt(let receipt)))) = item.outcome else {
                    throw V2ActorAuthenticationError.invalidRequest
                }
                let operation = items[item.index].operation
                #expect(try receipt.validates(identity: operation.identity, fingerprint: operation.fingerprint))
            }
        } catch { failure = error }
        await roomGate.openAndRemainOpen()
        await partGate.openAndRemainOpen()
        _ = await active?.result
        #expect((await fixture.host.drain(deadline: .now + .seconds(3))).completed)
        await fixture.inbound.stop()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("the signed Core ceiling splits a pending group into admissible frames")
    func smallCoreWindowSplitsBatch() async throws {
        let fixture = try await Fixture(maximumInboundRequests: 128, maximumSendWindowRequests: 2,
            maximumActiveRooms: 12, messageReceipts: true, maximumActivationWaitersPerHost: 64)
        let remote = try await makeBridgeSystem("small-core-window")
        let caller = V2RoomClusterClient(system: remote, signer: fixture.client,
            trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        var failure: (any Error)?
        do {
            let grant = try await fixture.open()
            #expect(grant.maximumSendClaim.requests == 2)
            try await caller.register(.init(identity: fixture.identity, endpointID: fixture.endpoint.id,
                address: "127.0.0.1", port: fixture.port, accessibleShardIDs: [fixture.owner.shardID],
                availableRooms: 12, isHealthy: true))
            try await withThrowingTaskGroup(of: Void.self) { tasks in
                for _ in 0..<8 {
                    let sender = UserID(uuid: UUID())
                    let op = try V2MessageSendOperationCommand(command: .init(roomID: .init(uuid: UUID()),
                        senderUserID: sender, clientMessageID: .init(uuid: UUID()), text: "small-window",
                        limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
                    tasks.addTask {
                        let result = try await caller.commands(core: fixture.identity.hostID)
                            .call(V2RoomMessageBatchItem(operation: op).request, principal: .user(sender), deadline: .now + .seconds(4))
                        guard case .messaging(.sendOperation(.receipt(let receipt))) = result,
                              try receipt.validates(identity: op.identity, fingerprint: op.fingerprint)
                        else { throw V2ActorAuthenticationError.invalidRequest }
                    }
                }
                try await tasks.waitForAll()
            }
            let metrics = await caller.callMetricsSnapshot()
            #expect(metrics.remoteSendDispatches >= 4)
            #expect(metrics.remoteMessageBatches > 0)
            #expect(await fixture.executionCount.snapshot() == 8)
        } catch { failure = error }
        #expect(await caller.quiesce(deadline: .now + .seconds(3)))
        await fixture.inbound.stop()
        _ = await fixture.host.drain(deadline: .now + .seconds(3))
        try await remote.shutdown()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("a held control reply cannot extend the batch admission deadline")
    func windowWaitExpiresIndependentlyOfControlRPC() async throws {
        let gate = RestoreGate()
        let fixture = try await Fixture(messageReceipts: true, windowGate: gate)
        let remote = try await makeBridgeSystem("held-window")
        let caller = V2RoomClusterClient(system: remote, signer: fixture.client,
            trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        var failure: (any Error)?
        do {
            try await caller.register(.init(identity: fixture.identity, endpointID: fixture.endpoint.id,
                address: "127.0.0.1", port: fixture.port, accessibleShardIDs: [fixture.owner.shardID],
                availableRooms: 2, isHealthy: true))
            let sender = UserID(uuid: UUID())
            let operation = try V2MessageSendOperationCommand(command: .init(roomID: fixture.room,
                senderUserID: sender, clientMessageID: .init(uuid: UUID()), text: "deadline", limits: .init(maxUTF8Bytes: 64)),
                firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
            let pending = Task {
                try await caller.commands(core: fixture.identity.hostID).call(V2RoomMessageBatchItem(operation: operation).request,
                    principal: .user(sender), deadline: .now + .seconds(3))
            }
            try await gate.waitForEntry()
            // Keep the physical reply held until the caller has independently expired.
            await #expect(throws: V2RoomCallFailure.notAccepted(.overloaded)) { try await pending.value }
            #expect(await fixture.executionCount.snapshot() == 0)
            #expect(await caller.callMetricsSnapshot().rpcAdmissionRejections["gateway_core_window_wait_expired"] == 1)
            #expect(await caller.callMetricsSnapshot().messageCreditWaits["gateway_core_wait_expired_control_pending"] == 1)
        } catch { failure = error }
        await gate.openAndRemainOpen()
        #expect(await caller.quiesce(deadline: .now + .seconds(3)))
        await fixture.inbound.stop()
        _ = await fixture.host.drain(deadline: .now + .seconds(3))
        try await remote.shutdown()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("a local TCP refusal preserves the authenticated session and never invokes the refused send")
    func localPrewriteRefusalKeepsCoreSession() async throws {
        let gate = RestoreGate()
        let fixture = try await Fixture(executeGate: gate, maximumInboundRequests: 16,
            maximumSendWindowRequests: 16, maximumSessionOpenAttempts: 1, transportCallsPerConnection: 1,
            messageReceipts: true, maximumActivationWaitersPerHost: 16)
        let remote = try await makeBridgeSystem("prewrite-refusal")
        let caller = V2RoomClusterClient(system: remote, signer: fixture.client,
            trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        let sender = UserID(uuid: UUID())
        func operation() throws -> V2RoomMessageBatchItem {
            .init(operation: try .init(command: .init(roomID: fixture.room, senderUserID: sender,
                clientMessageID: .init(uuid: UUID()), text: "accepted", limits: .init(maxUTF8Bytes: 64)),
                firstSubmissionDeadlineMilliseconds: 1_900_000_000_000))
        }
        var held: Task<V2RoomResponse, any Error>?
        var failure: (any Error)?
        do {
            try await caller.register(.init(identity: fixture.identity, endpointID: fixture.endpoint.id,
                address: "127.0.0.1", port: fixture.port, accessibleShardIDs: [fixture.owner.shardID],
                availableRooms: 2, isHealthy: true))
            let commands = caller.commands(core: fixture.identity.hostID)
            let first = try operation(), second = try operation()
            held = Task { try await commands.call(first.request, principal: .user(sender), deadline: .now + .seconds(5)) }
            try await gate.waitForEntry()
            await #expect(throws: V2RoomCallFailure.notAccepted(.overloaded)) {
                try await commands.call(second.request, principal: .user(sender), deadline: .now + .seconds(5))
            }
            #expect(await caller.callMetricsSnapshot().messageCreditWaits["gateway_core_local_prewrite_reclaimed"] == 1)
            await gate.openAndRemainOpen()
            _ = try await held?.value
            _ = try await commands.call(second.request, principal: .user(sender), deadline: .now + .seconds(5))
            #expect(await fixture.executionCount.snapshot() == 2)
        } catch { failure = error }
        await gate.openAndRemainOpen()
        _ = await held?.result
        _ = await caller.quiesce(deadline: .now + .seconds(3))
        _ = await fixture.host.drain(deadline: .now + .seconds(3))
        await fixture.inbound.stop()
        try await remote.shutdown()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("a saturated message sender expires the held batch before it can enter Core")
    func messageBatchCreditExpiryNeverDispatches() async throws {
        let gate = RestoreGate()
        // The Core grants sixteen items across all frames.
        let frameSlots = 16
        let fixture = try await Fixture(executeGate: gate, maximumInboundRequests: frameSlots * V2RoomMessageBatchItem.maximumCount, maximumSendWindowRequests: frameSlots,
            messageReceipts: true, maximumActivationWaitersPerHost: 64)
        let remote = try await makeBridgeSystem("v2-message-credit-caller")
        let caller = V2RoomClusterClient(system: remote, signer: fixture.client,
            trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        var inFlight: [Task<V2RoomResponse, any Error>] = []
        var failure: (any Error)?
        do {
            try await caller.register(.init(identity: fixture.identity, endpointID: fixture.endpoint.id,
                address: "127.0.0.1", port: fixture.port, accessibleShardIDs: [fixture.owner.shardID],
                availableRooms: 2, isHealthy: true))
            let sender = UserID(uuid: UUID())
            func operation() throws -> V2RoomMessageBatchItem {
                let value = try V2MessageSendOperationCommand(command: .init(roomID: fixture.room,
                    senderUserID: sender, clientMessageID: .init(uuid: UUID()), text: "accepted",
                    limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
                return .init(operation: value)
            }
            let baseline = await caller.callMetricsSnapshot().remoteSendDispatches
            for count in 1...frameSlots {
                let item = try operation()
                inFlight.append(Task {
                    try await caller.commands(core: fixture.identity.hostID).call(item.request, principal: .user(sender), deadline: .now + .seconds(5))
                })
                try await waitUntil { await caller.callMetricsSnapshot().remoteSendDispatches == baseline + UInt64(count) }
            }
            let delayed = try operation()
            await #expect(throws: V2RoomCallFailure.notAccepted(.overloaded)) {
                try await caller.commands(core: fixture.identity.hostID).call(delayed.request, principal: .user(sender), deadline: .now + .seconds(5))
            }
            let expired = await caller.callMetricsSnapshot()
            #expect(expired.rpcAdmissionRejections["gateway_core_window_wait_expired"] == 1)
            #expect(expired.remoteSendDispatches == baseline + UInt64(frameSlots))
            await gate.openAndRemainOpen()
            for task in inFlight { _ = try await task.value }
            _ = try await caller.commands(core: fixture.identity.hostID).call(delayed.request, principal: .user(sender), deadline: .now + .seconds(5))
            #expect(await fixture.executionCount.snapshot() == frameSlots + 1)
        } catch { failure = error }
        await gate.openAndRemainOpen()
        for task in inFlight { _ = try? await task.value }
        #expect(await caller.quiesce(deadline: .now + .seconds(3)))
        #expect((await fixture.host.drain(deadline: .now + .seconds(3))).completed)
        await fixture.inbound.stop()
        try await remote.shutdown()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("100 independent profile viewers cross real TCP in one authenticated invocation")
    func profileCohortAcrossTCP() async throws {
        let fixture = try await Fixture(coordinatorUserCalls: true, profileCohorts: true)
        let remote = try await makeBridgeSystem("v2-profile-caller")
        let caller = V2RoomClusterClient(system: remote, signer: fixture.coordinator,
            trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        var failure: (any Error)?
        do {
            try await caller.register(.init(identity: fixture.identity, endpointID: fixture.endpoint.id,
                address: "127.0.0.1", port: fixture.port, accessibleShardIDs: [fixture.owner.shardID],
                availableRooms: 2, isHealthy: true))
            let target = UserID(uuid: UUID())
            let requests = (0..<100).map { _ in V2ActorProfileVisibilityBatchWire(roomID: fixture.room,
                actorUserID: .init(uuid: UUID()), roomKind: .memberRoom, targetUserIDs: [target]) }
            let before = await caller.callMetricsSnapshot()
            let response = try await caller.commands(core: fixture.identity.hostID).call(.mediaAuthorization(.profileVisibilityCohort(.init(roomID: fixture.room, requests: requests))),
                principal: .service, deadline: .now + .seconds(5))
            guard case .mediaAuthorization(.profilesVisibleCohort(let proofs)) = response else {
                throw V2ActorAuthenticationError.invalidRequest
            }
            #expect(proofs.map(\.request) == requests)
            for (index, proof) in proofs.enumerated() {
                #expect(proof.activation.roomID == fixture.room && proof.activation.host == fixture.identity && proof.membershipRevision == 3)
                #expect(proof.visibleTargetUserIDs == (index.isMultiple(of: 2) ? [target] : []))
            }
            let after = await caller.callMetricsSnapshot()
            #expect(after.roomInvocations - before.roomInvocations == 1)
            #expect(await fixture.executionCount.snapshot() == 1)
        } catch { failure = error }
        #expect(await caller.quiesce(deadline: .now + .seconds(3)))
        #expect((await fixture.host.drain(deadline: .now + .seconds(3))).completed)
        await fixture.inbound.stop()
        try await remote.shutdown()
        try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    @Test("send failure diagnostics preserve authentication category without remote error text")
    func sendFailureDiagnostics() {
        #expect(V2RoomClusterPeer.sendFailureReason(V2ActorAuthenticationError.sessionExpired)
            == "authentication_sessionExpired")
        #expect(V2RoomClusterPeer.sendFailureReason(V2ActorAuthenticationError.replay)
            == "authentication_replay")
        #expect(V2RoomClusterPeer.sendFailureReason(IMActorError.remoteFailure) == "remote_failure")
        #expect(V2RoomClusterPeer.sendFailureReason(V2RoomCallFailure.outcomeUnknown) == "outcome_unknown")
        #expect(V2RoomClusterPeer.sendFailureReason(IMActorError.overloaded) == "overloaded")
        #expect(V2RoomClusterPeer.sendFailureReason(IMActorError.deadlineExceeded) == "deadline_exceeded")
        #expect(V2RoomClusterPeer.sendFailureReason(IMActorError.connectionLost) == "connection_lost")
        #expect(V2RoomClusterPeer.sendFailureReason(CancellationError()) == "cancelled")
    }

    @Test("concurrent discovery and suspension publish the actual Peer state")
    func concurrentDirectoryPublication() async throws {
        let fixture = try await Fixture()
        let directory = V2RoomClusterDirectory()
        let budget = V2RoomClusterBudget(configuration: fixture.configuration, maximumSessions: fixture.limits.maximumSessions)
        let control = V2RoomClusterDirectoryControl(directory: directory, maximumPeers: fixture.limits.maximumSessions,
            join: { _ in }, factory: { hostID in
                V2RoomClusterPeer(system: fixture.system, signer: fixture.coordinator, trust: fixture.trust,
                    limits: fixture.limits, configuration: fixture.configuration, callerIncarnation: UUID(),
                    localPort: nil, stableHostID: hostID, budget: budget)
            })
        do {
            let descriptor = try V2RoomClusterHostDescriptor(identity: fixture.identity,
                endpointID: fixture.endpoint.id, address: "127.0.0.1", port: fixture.port,
                accessibleShardIDs: ["allowed"], availableRooms: 2, isHealthy: true)
            try await control.install(descriptor, join: false)
            let peer = try #require(directory.inspectionPeer(for: fixture.identity.hostID))
            for _ in 0..<200 {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await control.install(descriptor, join: false) }
                    group.addTask { _ = await control.suspend(fixture.identity) }
                    try await group.waitForAll()
                }
                let actual = await peer.directorySuspended(fixture.identity)
                #expect(directory.routingSnapshot().suspended.contains(fixture.identity) == actual)
            }
        } catch {
            await control.stop()
            try await fixture.system.shutdown()
            throw error
        }
        await control.stop()
        try await fixture.system.shutdown()
    }
    @Test("published routing snapshots retain their version across restart and suspension")
    func routingSnapshotVersions() async throws {
        let fixture = try await Fixture()
        let caller = V2RoomClusterClient(system: fixture.system, signer: fixture.coordinator,
            trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        do {
            func descriptor(_ identity: V2ActorHostIdentity) throws -> V2RoomClusterHostDescriptor {
                try .init(identity: identity, endpointID: fixture.endpoint.id, address: "127.0.0.1",
                    port: fixture.port, accessibleShardIDs: ["allowed"], availableRooms: 2, isHealthy: true)
            }
            try await caller.installDiscovered(descriptor(fixture.identity))
            let old = caller.routingSnapshot()
            let replacement = V2ActorHostIdentity(hostID: fixture.identity.hostID, incarnationID: UUID())
            try await caller.installDiscovered(descriptor(replacement))
            #expect(try old.resolvePolicyHost(hostID: replacement.hostID, endpoint: "allowed") == fixture.identity)
            #expect(try caller.resolvePolicyHost(hostID: replacement.hostID, endpoint: "allowed") == replacement)
            _ = await caller.suspendUnreachableHost(replacement)
            #expect(throws: V2RoomCallFailure.notAccepted(.unavailable)) {
                try caller.resolvePolicyHost(hostID: replacement.hostID, endpoint: "allowed")
            }
            await caller.stop()
            #expect(throws: V2RoomCallFailure.notAccepted(.retired)) {
                try caller.resolvePolicyHost(hostID: replacement.hostID, endpoint: "allowed")
            }
        } catch {
            await caller.stop()
            try await fixture.system.shutdown()
            throw error
        }
        try await fixture.system.shutdown()
    }

    @Test("two authenticated callers race on a cold room, recover viewer states and cannot impersonate a viewer")
    func fixedCoreAcrossTCP() async throws {
        let fixture = try await Fixture(maximumInboundRequests: 32, coordinatorUserCalls: true, messageReceipts: true, maximumActivationWaitersPerHost: 16)
        let remote = try await makeBridgeSystem("fixed-core-command-caller")
        let a = V2RoomClusterClient(system: remote, signer: fixture.client, trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        let b = V2RoomClusterClient(system: remote, signer: fixture.coordinator, trust: fixture.trust, limits: fixture.limits, configuration: fixture.configuration)
        var failure: (any Error)?
        do {
            let descriptor = try V2RoomClusterHostDescriptor(identity: fixture.identity, endpointID: fixture.endpoint.id, address: "127.0.0.1",
                port: fixture.port, accessibleShardIDs: [fixture.owner.shardID], availableRooms: 2, isHealthy: true)
            try await a.register(descriptor); try await b.register(descriptor)
            let x = a.commands(core: fixture.identity.hostID), y = b.commands(core: fixture.identity.hostID)
            let user = UserID(uuid: UUID())
            func send() throws -> V2RoomRequest {
                .messaging(.sendOperation(try .init(command: .init(roomID: fixture.room, senderUserID: user,
                    clientMessageID: .init(uuid: UUID()), text: "accepted", limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)))
            }
            let first = try send(), second = try send()
            async let one = x.call(first, principal: .user(user), deadline: .now + .seconds(5))
            async let two = y.call(second, principal: .user(user), deadline: .now + .seconds(5))
            for value in try await [one, two] {
                guard case .messaging(.sendOperation(.receipt(let receipt))) = value, case .accepted = receipt.outcome else {
                    throw V2ActorAuthenticationError.invalidRequest
                }
            }
            #expect(await fixture.host.snapshot().activeRooms == 1)
            let queries = [user, UserID(uuid: UUID())].map { V2ActorRoomRecoveryItemQuery(roomID: fixture.room, actorUserID: $0, kind: .state) }
            let answers = try await y.recoveryStates(queries, deadline: .now + .seconds(5)) { _ in }
            #expect(answers.map(\.query) == queries)
            for answer in answers {
                guard case .success(.recovery(.state(.state(let state)))) = answer.result else { throw V2ActorAuthenticationError.invalidRequest }
                #expect(state.roomID == fixture.room)
            }
            let before = await fixture.executionCount.snapshot()
            do { _ = try await x.call(first, principal: .user(.init(uuid: UUID())), deadline: .now + .seconds(2)); Issue.record("impersonated user accepted") }
            catch {}
            #expect(await fixture.executionCount.snapshot() == before)
        } catch { failure = error }
        #expect(await a.quiesce(deadline: .now + .seconds(3)))
        #expect(await b.quiesce(deadline: .now + .seconds(3)))
        await fixture.inbound.stop()
        _ = await fixture.host.stop(deadline: .now + .seconds(3))
        try await remote.shutdown(); try await fixture.system.shutdown()
        if let failure { throw failure }
    }

    private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw V2ActorAuthenticationError.overloaded }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func expectAuthentication(_ expected: V2ActorAuthenticationError,
                                      action: () async throws -> Void) async {
        do { try await action(); Issue.record("unexpected authorization") }
        catch { #expect(error as? V2ActorAuthenticationError == expected) }
    }

    private struct FixedOwner: V2RoomDataOwnerResolving {
        let value: V2RoomDataOwner
        func owner(for roomID: RoomID) async throws -> V2RoomDataOwner { value }
    }

    private struct Fixture: Sendable {
        let system: IMActorSystem
        let endpoint: V2RoomHostEndpoint
        let inbound: V2RoomClusterInboundService
        let host: V2RoomActivationHost<V2RoomRequest, V2RoomResponse>
        let configuration: V2RoomRuntimeConfiguration
        let limits: V2ActorAuthenticationLimits
        let port: Int
        let room = RoomID(uuid: UUID())
        let owner: V2RoomDataOwner
        let identity: V2ActorHostIdentity
        let client: V2ActorSigningIdentity
        let coordinator: V2ActorSigningIdentity
        let trust: V2ActorTrustStore
        let generation = UUID()
        let executionCount: ExecutionCount

        init(restoreGate: RestoreGate? = nil, executeGate: RestoreGate? = nil,
             invalidationGate: RestoreGate? = nil,
             maximumInboundRequests: Int = 2, maximumSendWindowRequests: Int? = nil,
             maximumSessionOpenAttempts: Int = 3, transportCallsPerConnection: Int = 256,
             maximumActiveRooms: Int = 2, restoreGateRoom: RoomID? = nil, executeGateRoom: RoomID? = nil,
             coordinatorUserCalls: Bool = false, recoveryBatchGate: RecoveryBatchGate? = nil,
             profileCohorts: Bool = false, messageReceipts: Bool = false,
             maximumActivationWaitersPerHost: Int = 2, maximumConcurrentReservations: Int = 1,
             batchTerminalGate: RestoreGate? = nil, windowGate: RestoreGate? = nil,
             ownerShardID: String = "allowed",
             watchChanges: Bool = true,
             authenticationNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) async throws {
            owner = try .init(shardID: ownerShardID, epoch: 0)
            identity = .init(hostID: V2ActorHostID(uuid: UUID()), incarnationID: UUID())
            let clientKey = Curve25519.Signing.PrivateKey()
            let coordinatorKey = Curve25519.Signing.PrivateKey()
            let hostKey = Curve25519.Signing.PrivateKey()
            client = try .init(serviceID: V2ActorServiceID("gateway"),
                               privateKey: clientKey.rawRepresentation)
            coordinator = try .init(serviceID: V2ActorServiceID("coordinator"),
                                    privateKey: coordinatorKey.rawRepresentation)
            let signer = try V2ActorSigningIdentity(serviceID: V2ActorServiceID("host"),
                                                    privateKey: hostKey.rawRepresentation)
            trust = try .init(services: [
                .init(serviceID: client.serviceID, publicKey: clientKey.publicKey.rawRepresentation,
                      permissions: [.userRoomCalls]),
                .init(serviceID: coordinator.serviceID,
                      publicKey: coordinatorKey.publicKey.rawRepresentation,
                      permissions: coordinatorUserCalls ? [.roomCoordination, .userRoomCalls] : [.roomCoordination]),
                .init(serviceID: signer.serviceID, publicKey: hostKey.publicKey.rawRepresentation,
                      permissions: [], hostedIDs: [identity.hostID]),
            ])
            configuration = try V2RoomRuntimeConfiguration(
                maximumActiveRooms: maximumActiveRooms, maximumConcurrentRestores: 1,
                maximumActivationWaitersPerRoom: 2, maximumPendingActivations: min(maximumActiveRooms, maximumActivationWaitersPerHost),
                maximumActivationWaitersPerHost: maximumActivationWaitersPerHost, maximumConcurrentResolutions: min(maximumActiveRooms, maximumActivationWaitersPerHost),
                maximumConcurrentReservations: maximumConcurrentReservations,
                maximumSessionOpenAttempts: maximumSessionOpenAttempts
            )
            let count = ExecutionCount()
            executionCount = count
            host = .init(
                identity: identity, placement: PlacementFixedHostFixture(host: identity), configuration: configuration,
                budget: V2RoomCommandBudget(configuration: configuration), classify: {
                    if let count = $0.profileVisibilityTargetCount { return .profileVisibility(targetCount: count) }
                    return .barrier
                },
                factory: .init(recoveryBatch: { items in
                    if let recoveryBatchGate { await recoveryBatchGate.execute(items.count) }
                    return .committed(items.map { item in
                        .init(token: item.token, query: item.query,
                            outcome: .result(.recovery(.state(.state(.init(roomID: item.query.roomID,
                                ownerEpoch: UInt64(item.token.owner.epoch), viewerMembershipRevision: 1,
                                head: 7, trimmedThrough: 0, readThrough: 0, latestOwnMessageSequence: 0))))))
                    })
                }) { token in
                    .init(restore: { _ in
                        if let restoreGate, restoreGateRoom == nil || restoreGateRoom == token.roomID {
                            await restoreGate.wait()
                        }
                    },
                          execute: { turn in
                              if let executeGate, executeGateRoom == nil || executeGateRoom == token.roomID {
                                  await executeGate.wait()
                              }
                              await count.record()
                              if profileCohorts {
                                  let now = Date()
                                  return .committed(turn.items.map { item in
                                      guard case .mediaAuthorization(.profileVisibilityCohort(let request)) = item.request else {
                                          return .recovery(.failure(.invalidRequest))
                                      }
                                      return .mediaAuthorization(.profilesVisibleCohort(request.requests.enumerated().map { index, input in
                                          .init(request: input, activation: token, membershipRevision: 3,
                                              visibleTargetUserIDs: index.isMultiple(of: 2) ? input.targetUserIDs : [],
                                              observedAt: now, activationExpiresAt: now.addingTimeInterval(20), permissionRevision: 1)
                                      }))
                                  })
                              }
                              if messageReceipts {
                                  do {
                                      return .committed(try turn.items.map { item in
                                          guard case .messaging(.sendOperation(let operation)) = item.request else {
                                              throw V2ActorAuthenticationError.invalidRequest
                                          }
                                          let outcome: V2MessageSendOperationTerminalOutcome = operation.command.text == "denied"
                                              ? .rejected(.permissionDenied)
                                              : .accepted(try .init(messageID: .init(uuid: UUID()), roomSequence: 1))
                                          return .messaging(.sendOperation(.receipt(try .init(identity: operation.identity,
                                              fingerprint: operation.fingerprint, outcome: outcome, resolvedAtMilliseconds: 1))))
                                      })
                                  } catch { return .outcomeUnknown }
                              }
                              return .committed(turn.items.map { _ in .recovery(.failure(.invalidRequest)) })
                          },
                          invalidateReservation: { _ in
                              if let invalidationGate { await invalidationGate.wait() }
                          }, close: {})
                }
            )
            system = try await makeBridgeSystem("v2-room-bridge-test", calls: transportCallsPerConnection, servesBatches: true)
            port = system.node.endpoint.port
            limits = try V2ActorAuthenticationLimits()
            inbound = try .init(
                identity: identity, host: host, addressing: .init(host: host, owners: FixedOwner(value: owner), limits: configuration),
                authenticator: .init(host: identity, trust: trust, limits: limits, now: authenticationNow), signer: signer,
                limits: limits, allowedShards: [owner.shardID],
                serviceShardAccess: [client.serviceID: [owner.shardID],
                                     coordinator.serviceID: [owner.shardID]],
                maximumInboundRequests: maximumInboundRequests, maximumSendWindowRequests: maximumSendWindowRequests,
                localGeneration: generation
            )
            if batchTerminalGate != nil || windowGate != nil {
                endpoint = try V2RoomHostEndpoint.hosted(actorSystem: system,
                    service: DelayedBatchTerminal(service: inbound, gate: batchTerminalGate, windowGate: windowGate))
            } else {
                endpoint = try V2RoomHostEndpoint.hosted(actorSystem: system, service: inbound)
            }
            await host.start()
        }

        func open() async throws -> V2ActorSessionGrant {
            let hello = V2ActorSessionHello(serviceID: client.serviceID, callerIncarnation: UUID(),
                                            recipient: identity, handshakeID: UUID())
            let reply = try await endpoint.openSession(client.sign(hello, maximumBytes: 10_000))
            return try trust.verifySessionGrant(reply, for: hello, maximumBytes: 10_000)
        }

        func claimedBatch(grant: V2ActorSessionGrant, items: [V2RoomMessageBatchItem]) async throws -> V2ActorAuthenticatedCall {
            let request = V2ActorRPCRequest.messageBatch(items)
            let cost = try request.measuredSendBytes!.reduce(V2RoomSendCost.zero) { try $0.adding(.init(requests: 1, bytes: $1)) }
            let update = call(grant: grant, sequence: 1, request: .sendWindow(demand: cost, returned: .zero))
            let reply = try await endpoint.updateSendWindow(client.sign(update, maximumBytes: 4096))
            guard case .sendWindow(let amount) = try trust.verifyReply(reply, for: update, maximumBytes: 4096),
                  amount.covers(cost) else { throw V2ActorAuthenticationError.overloaded }
            return call(grant: grant, sequence: 2, request: request, claim: .init(batch: 1, cost: cost))
        }

        func call(grant: V2ActorSessionGrant, sequence: UInt64,
                  request: V2ActorRPCRequest,
                  principal: V2ActorCallPrincipal = .service, claim: V2RoomSendClaim? = nil) -> V2ActorAuthenticatedCall {
            .init(serviceID: client.serviceID, callerIncarnation: grant.callerIncarnation,
                  recipient: identity, sessionID: grant.sessionID, sequence: sequence,
                  attemptID: UUID(), traceID: UUID(), remainingBudget: try! .init(2_000),
                  principal: principal, sendClaim: claim, request: request)
        }
    }

    private actor RecoveryBatchGate {
        private var blocked = false
        private var held: [CheckedContinuation<Void, Never>] = []
        private(set) var executedItemCounts: [Int] = []
        var heldCount: Int { held.count }
        func hold() { blocked = true }
        func execute(_ count: Int) async {
            executedItemCounts.append(count)
            if blocked { await withCheckedContinuation { held.append($0) } }
        }
        func release() {
            blocked = false
            let old = held; held.removeAll()
            for continuation in old { continuation.resume() }
        }
    }

    private struct DelayedBatchTerminal: V2MessageBatchInboundServing {
        let service: V2RoomClusterInboundService
        let gate: RestoreGate?
        let windowGate: RestoreGate?

        func updateSendWindow(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
            await windowGate?.wait()
            return try await service.updateSendWindow(packet)
        }
        func openSession(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
            try await service.openSession(packet)
        }
        func closeSession(_ packet: V2ActorSignedPacket) async throws {
            try await service.closeSession(packet)
        }
        func exchange(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
            try await service.exchange(packet)
        }
        func exchangeMessage(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket { try await service.exchangeMessage(packet) }
        func exchangeMessageBatch(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
            let terminal = try await service.exchangeMessageBatch(packet)
            await gate?.wait()
            return terminal
        }
    }

    private actor RestoreGate {
        private var entered = false
        private var remainOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        var parked: Int { waiters.count }

        func wait() async {
            entered = true
            if remainOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func waitForEntry() async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !entered {
                guard ContinuousClock.now < deadline else { throw V2ActorAuthenticationError.overloaded }
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        func open() { if !waiters.isEmpty { waiters.removeFirst().resume() } }

        func openAndRemainOpen() {
            remainOpen = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    private actor ExecutionCount {
        private var value = 0

        func record() { value += 1 }
        func snapshot() -> Int { value }
    }
}

private func makeBridgeSystem(_ name: String, calls: Int = 256, servesBatches: Bool = false) async throws -> IMActorSystem {
    var attemptsRemaining = 4
    while true {
        var settings = IMActorSystemSettings(name: name, host: "127.0.0.1",
            port: Int.random(in: 20_000...29_999))
        if servesBatches {
            settings.inboundStreamingMethod = V2ActorRPCManifest.submitMessageBatchID
            settings.tracedControlMethod = V2ActorRPCManifest.updateSendWindowID
        }
        settings.threadPoolSize = 1
        settings.maximumCallsPerConnection = calls
        settings.traceInboundDispatch = { V2SendPathTrace.enabled }
        settings.errorTypes = [V2ActorAuthenticationError.self]
        do {
            return try await V2ActorRPCManifest.makeSystem(name, settings: settings)
        } catch let error as IOError where error.errnoCode == EADDRINUSE && attemptsRemaining > 1 {
            attemptsRemaining -= 1
        }
    }
}
