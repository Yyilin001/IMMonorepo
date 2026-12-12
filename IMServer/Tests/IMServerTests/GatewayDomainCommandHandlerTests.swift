@testable import IMServerApplication
@testable import IMServerContracts
import AsyncKit
import Foundation
import IMActorContracts
import IMCore
import IMRealtimeProtocol
import IMServerHTTP
@testable import IMServer
@testable import IMServerInfrastructure
import Synchronization
import Testing
@testable import IMServerGateway

@Suite("gateway domain command handler")
struct GatewayDomainCommandHandlerTests {
    @Test("message operations defer a proven refusal and reconcile an unknown outcome")
    func messageOperationInternalFailureDiagnostics() async throws {
        let fixture = try GatewayDomainFixture()
        let operation = try MessageSendOperationCommand(
            command: .init(roomID: fixture.roomID, senderUserID: fixture.userID,
                clientMessageID: fixture.clientMessageID, text: "diagnostic",
                limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
        let failures: [(RoomCallFailure, String, String)] = [
            (.notAccepted(.overloaded), "not_accepted", "overloaded"),
            (.rolledBack(.overloaded), "rolled_back", "overloaded"),
            (.notAccepted(.unavailable), "not_accepted", "unavailable"),
            (.rolledBack(.deadlineExceeded), "rolled_back", "deadline_exceeded"),
            (.notAccepted(.authorityLost), "not_accepted", "lease_lost"),
            (.notAccepted(.deadlineExceeded), "not_accepted", "deadline_exceeded"),
            (.notAccepted(.roomCapacityExhausted), "not_accepted", "room_capacity_exhausted"),
            (.notAccepted(.unsupportedVersion), "not_accepted", "unsupported_version"),
            (.outcomeUnknown, "outcome_unknown", "none")
        ]
        for (failure, disposition, reason) in failures {
            for recovering in [false, true] {
                let metrics = PrometheusTelemetrySink()
                let client = RoomRefMessagingClient(callTimeout: try .init(1_000)) { _, _, _ in throw failure }
                let handler = makeGatewayDomainCommandHandler(messageSendOperations: client,
                    sync: fixture.syncService(), telemetry: metrics)
                var envelope = IMEnvelope()
                if recovering {
                    envelope.messageSendOperationRecover = try MessageSendOperationWireCodec.encode(recovery:
                        try .init(identity: operation.identity, fingerprint: operation.fingerprint,
                            domainFingerprint: operation.command.fingerprint,
                            firstSubmissionDeadlineMilliseconds: operation.firstSubmissionDeadlineMilliseconds))
                } else {
                    envelope.messageSendOperation = try MessageSendOperationWireCodec.encode(command: operation)
                }
                let response = try await handler.handle(envelope: envelope, identity: fixture.identity)
                if reason == "unsupported_version" {
                    #expect(response.error.code == "UNSUPPORTED_VERSION")
                    #expect(!response.error.retryable)
                } else if failure != .outcomeUnknown {
                    guard case .messageSendOperationResult(let wire)? = response.body,
                          case .deferred(let hint) = try MessageSendOperationWireCodec.decode(result: wire) else {
                        Issue.record("proven refusal did not return a correlated deferral")
                        continue
                    }
                    #expect(hint.validates(identity: try operation.identity, fingerprint: try operation.fingerprint))
                    let overloaded = reason == "overloaded" || reason == "room_capacity_exhausted"
                    #expect(hint.reason == .admissionUnavailable)
                    if !recovering && overloaded {
                        #expect((300...800).contains(hint.retryAfterMilliseconds ?? 0))
                    } else {
                        #expect(hint.retryAfterMilliseconds == nil)
                    }
                } else {
                    #expect(response.error.code == "UNAVAILABLE" && response.error.retryable)
                    #expect(response.error.retryAfterSeconds == 0)
                }
                let rendered = await metrics.renderPrometheus()
                let command = recovering ? "message_send_operation_recover" : "message_send_operation"
                #expect(rendered.contains("im_gateway_message_operation_internal_failures_total{command=\"\(command)\",disposition=\"\(disposition)\",reason=\"\(reason)\"} 1"))
                #expect(!rendered.contains(fixture.roomID.rawValue))
                #expect(!rendered.contains(fixture.userID.rawValue))
            }
        }
    }

    @Test("Queries and explicit closes are admitted by the Core",
          arguments: [OperationRecoveryRequest.Action.query, .closeIfAbsent])
    func messageRecoveryAdmission(action: OperationRecoveryRequest.Action) async throws {
        let fixture = try GatewayDomainFixture()
        let operation = try MessageSendOperationCommand(command: .init(roomID: fixture.roomID,
            senderUserID: fixture.userID, clientMessageID: fixture.clientMessageID,
            text: "query", limits: .init(maxUTF8Bytes: 64)),
            firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
        let client = RoomRefMessagingClient(callTimeout: try .init(1_000)) { command, actor, _ in
            guard case .messaging(.recoverSendOperation(let request)) = command else { throw RoomCallFailure.outcomeUnknown }
            #expect(request.identity.accountID == fixture.userID && actor == fixture.userID)
            #expect(request.action == action)
            return .messaging(.sendOperation(.unresolved))
        }
        let admission = DatabaseWorkAdmissionController(policy: .init(
            maximumForegroundWriteInFlight: 1, maximumInteractiveReadInFlight: 1,
            maximumSyncInFlight: 1, maximumForegroundWriteQueued: 1,
            maximumInteractiveReadQueued: 1, maximumSyncQueued: 1, timeout: .milliseconds(40)))
        let handler = makeGatewayDomainCommandHandler(messageSendOperations: client,
            sync: fixture.syncService(), databaseWorkAdmission: admission, roomCommandsHostAdmitted: true)
        var query = IMEnvelope()
        query.messageSendOperationRecover = try MessageSendOperationWireCodec.encode(recovery:
            try .init(identity: operation.identity, fingerprint: operation.fingerprint,
                domainFingerprint: operation.command.fingerprint, action: action,
                firstSubmissionDeadlineMilliseconds: operation.firstSubmissionDeadlineMilliseconds))
        let response = try await handler.handle(envelope: query, identity: fixture.identity)
        #expect(try MessageSendOperationWireCodec.decode(result: response.messageSendOperationResult) == .unresolved)
        let snapshot = await admission.snapshot()
        #expect(snapshot.interactiveRead.admittedRequests == 0)
        #expect(snapshot.foregroundWrite.admittedRequests == 0)
        #expect(snapshot.interactiveRead.inFlight == 0)
        #expect(snapshot.foregroundWrite.inFlight == 0)
        let other = AuthenticatedConnection(userID: .init(uuid: UUID()),
            deviceID: fixture.deviceID, capabilityProfile: "base")
        #expect(try await handler.handle(envelope: query, identity: other).error.code == "FORBIDDEN")
    }

    @Test("TCP submission and recovery preserve one room operation receipt")
    func tcpSharedRoomOperation() async throws {
        let fixture = try GatewayDomainFixture()
        let store = GatewaySharedSendOperationStore()
        let client = RoomRefMessagingClient(callTimeout: try .init(1_000)) { request, actor, _ in
            try await store.invoke(request, actor: actor)
        }
        let handler = makeGatewayDomainCommandHandler(
            messageSendOperations: client, sync: fixture.syncService())
        let operation = try MessageSendOperationCommand(
            command: .init(roomID: fixture.roomID, senderUserID: fixture.userID,
                           clientMessageID: fixture.clientMessageID, text: "one",
                           limits: .init(maxUTF8Bytes: 64)),
            firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
        var submission = IMEnvelope()
        submission.messageSendOperation = try MessageSendOperationWireCodec.encode(command: operation)
        let submitted = try await handler.handle(envelope: submission, identity: fixture.identity)
        let receipt = try MessageSendOperationWireCodec.decode(result: submitted.messageSendOperationResult)
        guard case .receipt = receipt else { Issue.record("TCP submission must produce the durable receipt"); return }
        var recover = IMEnvelope()
        recover.messageSendOperationRecover = try MessageSendOperationWireCodec.encode(recovery:
            try .init(identity: operation.identity, fingerprint: operation.fingerprint,
                      domainFingerprint: operation.command.fingerprint,
                      firstSubmissionDeadlineMilliseconds: operation.firstSubmissionDeadlineMilliseconds))
        let recovered = try await handler.handle(envelope: recover, identity: fixture.identity)
        #expect(try MessageSendOperationWireCodec.decode(result: recovered.messageSendOperationResult) == receipt)
        let repeated = try await handler.handle(envelope: submission, identity: fixture.identity)
        #expect(try MessageSendOperationWireCodec.decode(result: repeated.messageSendOperationResult) == receipt)
        #expect(await store.executions == 1)
    }
    @Test("TCP preserves a typed rate deferral bound to the authenticated operation")
    func messageSendOperationRateDeferral() async throws {
        let fixture = try GatewayDomainFixture()
        let operation = try MessageSendOperationCommand(command: .init(roomID: fixture.roomID,
            senderUserID: fixture.userID, clientMessageID: fixture.clientMessageID, text: "Rate",
            limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
        let hint = try MessageOperationRetryHint(identity: operation.identity, fingerprint: operation.fingerprint,
            reason: .rateLimited, retryAfterMilliseconds: 1_200)
        let client = RoomRefMessagingClient(callTimeout: try .init(1_000)) { request, actor, _ in
            guard actor == fixture.userID, case .messaging(.sendOperation(let command)) = request,
                  command == operation else { throw RoomCallFailure.outcomeUnknown }
            return .messaging(.sendOperation(.deferred(hint)))
        }
        let handler = makeGatewayDomainCommandHandler(messageSendOperations: client, sync: fixture.syncService())
        var envelope = IMEnvelope()
        envelope.messageSendOperation = try MessageSendOperationWireCodec.encode(command: operation)
        let response = try await handler.handle(envelope: envelope, identity: fixture.identity)
        #expect(try MessageSendOperationWireCodec.decode(result: response.messageSendOperationResult) == .deferred(hint))
    }

    @Test("Gateway send and recover share the authenticated room operation identity")
    func messageSendOperationIdentity() async throws {
        let fixture = try GatewayDomainFixture()
        let messages = GatewayMessageSendOperationProbe()
        let handler = makeGatewayDomainCommandHandler(
            messageSendOperations: messages, sync: fixture.syncService())
        let operation = try MessageSendOperationCommand(
            command: .init(roomID: fixture.roomID, senderUserID: fixture.userID,
                           clientMessageID: fixture.clientMessageID, text: "hello",
                           limits: .init(maxUTF8Bytes: 64)),
            firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
        var submission = IMEnvelope()
        submission.messageSendOperation = try MessageSendOperationWireCodec.encode(command: operation)
        let submitted = try await handler.handle(envelope: submission, identity: fixture.identity)
        #expect(try MessageSendOperationWireCodec.decode(result: submitted.messageSendOperationResult) == .unresolved)
        #expect(await messages.submitted == operation)

        let recovery = try MessageSendOperationRecoveryRequest(
            identity: operation.identity, fingerprint: operation.fingerprint,
            domainFingerprint: operation.command.fingerprint,
            firstSubmissionDeadlineMilliseconds: operation.firstSubmissionDeadlineMilliseconds)
        var query = IMEnvelope()
        query.messageSendOperationRecover = try MessageSendOperationWireCodec.encode(recovery: recovery)
        let recovered = try await handler.handle(envelope: query, identity: fixture.identity)
        #expect(try MessageSendOperationWireCodec.decode(result: recovered.messageSendOperationResult) == .unresolved)
        #expect(await messages.recovered == recovery)

        let other = AuthenticatedConnection(userID: UserID(uuid: UUID()),
                                               deviceID: fixture.deviceID, capabilityProfile: "base")
        let denied = try await handler.handle(envelope: submission, identity: other)
        #expect(denied.error.code == "FORBIDDEN")
        #expect(await messages.submissionCount == 1)
        let deniedRecovery = try await handler.handle(envelope: query, identity: other)
        #expect(deniedRecovery.error.code == "FORBIDDEN")
        #expect(await messages.recoveryCount == 1)
    }
    @Test("retired domain wire fields cannot invoke a Gateway mutation", arguments: [20, 22, 24, 26, 28, 51, 53, 55, 57, 58, 67, 69, 71, 72, 97, 99, 101, 103, 105, 106])
    func retiredMutationWireIsNotExecutable(field: Int) async throws {
        let fixture = try GatewayDomainFixture()
        let handler = makeGatewayDomainCommandHandler( sync: fixture.syncService())
        var tag = UInt64(field << 3 | 2), bytes = Data()
        repeat { var byte = UInt8(tag & 0x7f); tag >>= 7; if tag != 0 { byte |= 0x80 }; bytes.append(byte) } while tag != 0
        bytes.append(0)
        let request = try IMEnvelope(serializedBytes: bytes)
        #expect(request.body == nil)
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == "INVALID_ARGUMENT")
        #expect(!response.error.retryable)
    }

    @Test("Account directory waits for authority through a retryable response")
    func accountCoverageAuthorityPending() async throws {
        let fixture = try GatewayDomainFixture(), probe = GatewayAccountStartProbe(authorityPending: true)
        let handler = makeGatewayDomainCommandHandler(accountChanges: probe, sync: fixture.syncService())
        var request = IMEnvelope(); request.accountRoomChangesStart = .init()
        let response = try await handler.handle(envelope: request, identity: fixture.identity,
            originatingConnectionID: UUID())
        #expect(response.error.code == "UNAVAILABLE")
        #expect(response.error.retryable)
    }

    @Test("Account coverage start uses the authenticated origin connection", arguments: [false, true])
    func accountCoverageStart(hasOrigin: Bool) async throws {
        let fixture = try GatewayDomainFixture(), probe = GatewayAccountStartProbe()
        let handler = makeGatewayDomainCommandHandler(
            accountChanges: probe, sync: fixture.syncService())
        let connection = UUID()
        var request = IMEnvelope(); request.accountRoomChangesStart = .init()
        let response = try await handler.handle(envelope: request, identity: fixture.identity,
            originatingConnectionID: hasOrigin ? connection : nil)
        if hasOrigin {
            #expect(response.accountRoomChangesReady.connectionEpoch == probe.epoch.wireBytes)
            #expect(await probe.connectionID == connection)
            #expect(await probe.userID == fixture.userID)
        } else {
            #expect(response.error.code == "UNAVAILABLE")
            #expect(await probe.connectionID == nil)
        }
    }

    @Test("Recovery reads receive the authenticated actor", arguments: [0, 1, 2])
    func recoveryAuthenticatedActor(batch: Int) async throws {
        let fixture = try GatewayDomainFixture()
        let recovery = GatewayRecoveryProbe()
        let handler = makeGatewayDomainCommandHandler(
            roomRecovery: recovery, sync: fixture.syncService())
        var request = IMEnvelope()
        if batch == 2 { request.roomLatestVisibleBatch.roomIds = [try fixture.roomID.requireWireBytes()] }
        else if batch == 1 { request.roomSyncStateBatch.roomIds = [try fixture.roomID.requireWireBytes()] }
        else { request.userRoomDirectoryList.pageSize = 10 }
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(await recovery.actor == fixture.userID)
        if batch == 2 { #expect(response.body == .roomLatestVisibleBatchResult(.init())) }
        else if batch == 1 { #expect(response.body == .roomSyncStateBatchResult(.init())) }
        else { #expect(response.body == .userRoomDirectoryPage(.init())) }
    }

    @Test("Recovery topology errors explicitly request a fresh directory scan")
    func recoveryTopologyReset() async throws {
        let fixture = try GatewayDomainFixture()
        let handler = makeGatewayDomainCommandHandler(
            roomRecovery: GatewayRecoveryProbe(failure: .topologyChanged), sync: fixture.syncService())
        var request = IMEnvelope()
        request.userRoomDirectoryList.pageSize = 10
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == "ROOM_DIRECTORY_RESET_REQUIRED")
        #expect(response.error.retryable)
    }

    @Test("Snapshot preparation preserves bounded retry intervals and recovers from invalid intervals")
    func snapshotPreparationRetryIntervals() async throws {
        let fixture = try GatewayDomainFixture()
        let cases: [(Double, UInt32?)] = [
            (.nan, nil), (.infinity, nil), (-.infinity, nil),
            (.greatestFiniteMagnitude, nil), (-.greatestFiniteMagnitude, nil),
            (-1, nil), (-0.1, nil), (0, 0), (0.001, 1), (0.999, 1),
            (1, 1), (1.001, 2), (2.25, 3),
            (Double(UInt32.max) - 0.25, UInt32.max), (Double(UInt32.max), UInt32.max),
            (Double(UInt32.max) + 0.25, nil)
        ]
        for (interval, expected) in cases {
            let store = GatewaySnapshotClockStore(retryAfter: interval)
            let handler = makeGatewayDomainCommandHandler(
                sync: .init(store: store, now: { fixture.now }))
            var request = IMEnvelope()
            request.syncPull.localGeneration = 1
            request.syncPull.appliedSequence = 0
            request.syncPull.requireSnapshot = true
            request.syncPull.maxRecords = 10
            let response = try await handler.handle(envelope: request, identity: fixture.identity)
            #expect(response.error.code == (expected == nil ? "UNAVAILABLE" : "RESET_PREPARING"))
            #expect(response.error.retryAfterSeconds == (expected ?? 0))
            #expect(response.error.retryable)

            await store.setRetryAfter(1.25)
            let recovered = try await handler.handle(envelope: request, identity: fixture.identity)
            #expect(recovered.error.code == "RESET_PREPARING" && recovered.error.retryable)
            #expect(recovered.error.retryAfterSeconds == 2)
            #expect(await store.calls == 2)
        }
    }

    @Test("Snapshot reset and manifest responses reject invalid expiry and preserve signed milliseconds on retry",
          arguments: [false, true], [Double.nan, .infinity, -.infinity,
              .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
              Double(Int64.max) / 1_000, -Double(Int64.max) / 500])
    func snapshotExpiryResponseBoundary(manifest: Bool, seconds: Double) async throws {
        let fixture = try GatewayDomainFixture()
        let store = GatewaySnapshotClockStore(expiresAt: Date(timeIntervalSince1970: seconds))
        let handler = makeGatewayDomainCommandHandler(
            sync: .init(store: store, now: { fixture.now }))
        var request = IMEnvelope()
        if manifest {
            request.syncSnapshot.snapshotID = try store.snapshotID.requireWireBytes()
            request.syncSnapshot.generation = 1
        } else {
            request.syncPull.localGeneration = 1
            request.syncPull.appliedSequence = 0
            request.syncPull.requireSnapshot = true
            request.syncPull.maxRecords = 10
        }
        let failed = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(failed.error.code == "UNAVAILABLE" && failed.error.retryable)
        #expect(failed.error.retryAfterSeconds == 0)
        for (dateSeconds, expectedMilliseconds): (Double, Int64) in [(-1.25, -1_250), (0, 0), (1_750_000_000.125, 1_750_000_000_125)] {
            await store.setExpiry(Date(timeIntervalSince1970: dateSeconds))
            let response = try await handler.handle(envelope: request, identity: fixture.identity)
            #expect(response.error.code.isEmpty)
            if manifest {
                #expect(response.snapshotManifest.snapshotID == store.snapshotID.wireBytes)
                #expect(response.snapshotManifest.expiresAtMs == expectedMilliseconds)
                #expect(response.snapshotManifest.generation == 1)
                #expect(response.snapshotManifest.baseUserSyncSequence == 7)
            } else {
                #expect(response.resetRequired.snapshotID == store.snapshotID.wireBytes)
                #expect(response.resetRequired.expiresAtMs == expectedMilliseconds)
                #expect(response.resetRequired.generation == 1)
                #expect(response.resetRequired.baseUserSyncSequence == 7)
            }
        }
        #expect(await store.calls == 4)
    }

    @Test("Out-of-range receipt sequences are nonretryable request errors before storage or replay",
          arguments: [UInt64(0), UInt64(Int64.max) + 1, UInt64.max])
    func receiptSequenceRangeIsARequestError(_ invalid: UInt64) async throws {
        let fixture = try GatewayDomainFixture()
        let store = GatewayReadReceiptSequenceStore()
        let handler = makeGatewayDomainCommandHandler(
            readReceipt: .init(store: store, now: { fixture.now }), sync: fixture.syncService())
        var request = IMEnvelope()
        request.recordReadReceipt.roomID = try fixture.roomID.requireWireBytes()
        request.recordReadReceipt.operationID = UUID().wireBytes
        for expectedCalls in 0...1 {
            request.recordReadReceipt.readThroughRoomSequence = invalid
            let rejected = try await handler.handle(envelope: request, identity: fixture.identity)
            #expect(rejected.error.code == "INVALID_ARGUMENT" && !rejected.error.retryable)
            #expect(await store.calls == expectedCalls)
            request.recordReadReceipt.readThroughRoomSequence = UInt64(Int64.max)
            let valid = try await handler.handle(envelope: request, identity: fixture.identity)
            #expect(valid.readReceiptRecorded.readThroughRoomSequence == UInt64(Int64.max))
            #expect(valid.readReceiptRecorded.recordedAtMs == 1_750_000_000_000)
        }
        #expect(await store.calls == 2)
    }

    @Test("Domain timestamp responses reject unencodable dates and recover on retry",
          arguments: [false, true], ["receipt", "live-get", "presence", "conversation", "conversation-mute"])
    func remainingResponseTimestampBoundaries(replay: Bool, path: String) async throws {
        let fixture = try GatewayDomainFixture()
        let _ = try CapacityProfile(id: "standard", limits: fixture.profile)
        let operation = UUID().wireBytes
        let valid = Date(timeIntervalSince1970: 1_750_000_000.125)
        var request = IMEnvelope()
        switch path {
        case "conversation", "conversation-mute":
            request.setConversationState.roomID = try fixture.roomID.requireWireBytes()
            request.setConversationState.firstSubmissionDeadlineMs=UInt64(Int64.max)
            request.setConversationState.operationID = operation
        case "receipt":
            request.recordReadReceipt.operationID = operation; request.recordReadReceipt.roomID = try fixture.roomID.requireWireBytes(); request.recordReadReceipt.readThroughRoomSequence = 3
        case "live-get": request.getLiveActivityPreferences = .init()
        default: request.subscribePresence.roomID = try fixture.roomID.requireWireBytes()
        }
        for seconds in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, Double(Int64.max) / 1_000, -Double(Int64.max) / 500] {
            let store = GatewayResponseClockStore(date: Date(timeIntervalSince1970: seconds), replay: replay,
                muteExpiryOnly: path == "conversation-mute")
            let handler = makeGatewayDomainCommandHandler(
                readReceipt: .init(store: store, now: { fixture.now }), liveActivity: .init(store: store),
                conversationCapabilities: .init(store: store, now: { fixture.now }),
                sync: fixture.syncService())
            let failed = try await handler.handle(envelope: request, identity: fixture.identity)
            #expect(failed.error.code == "UNAVAILABLE" && failed.error.retryable && failed.error.retryAfterSeconds == 0)
            for (recoveredDate, expectedMilliseconds) in [(valid, Int64(1_750_000_000_125)), (Date(timeIntervalSince1970: 0), 0), (Date(timeIntervalSince1970: -1.25), -1_250)] {
                await store.recover(at: recoveredDate)
                let response = try await handler.handle(envelope: request, identity: fixture.identity)
                let milliseconds: Int64
                switch path {
                case "conversation": milliseconds = response.personalPreferenceReceipt.conversationState.updatedAtMs
                case "conversation-mute": milliseconds = response.personalPreferenceReceipt.conversationState.muteUntilMs
                case "receipt": milliseconds = response.readReceiptRecorded.recordedAtMs
                case "live-get": milliseconds = response.liveActivityPreferences.updatedAtMs
                default: milliseconds = response.presenceSubscribed.expiresAtMs
                }
                #expect(milliseconds == expectedMilliseconds)
            }
            #expect(await store.calls == 4)
        }
    }

    @Test("invalid unsubscribe room IDs return argument errors without closing or removing subscriptions",
          arguments: ["group", "presence", "typing"])
    func unsubscribeRoomValidation(kind: String) async throws {
        let fixture = try GatewayDomainFixture()
        let registry = DeviceConnectionRegistry(foregroundFrameLimits: fixtureForegroundFrameLimits), connectionID = UUID()
        if kind == "group" {
            _ = try await registry.configureRoomSubscriptionIngress(authority: .init())
        }
        let version = UInt8(IMProtocolVersion.current)
        let limits = try FrameLimits(maximumPayloadBytes: 4_096, acceptedVersions: [0, version])
        let handler = makeGatewayDomainCommandHandler( sync: fixture.syncService())
        let stream = GatewayByteStream(frameLimits: limits,
            session: .init(limits: try .init(maximumInFlightRequests: 1),
                authenticator: GatewayResponseAuthenticator(userID: fixture.userID),
                capabilityProfile: "base", commandAdmission: AllowingGatewayCommandAdmission()),
            handler: handler, connectionID: connectionID, registry: registry)
        func exchange(_ request: IMEnvelope, version: UInt8) async throws -> IMEnvelope {
            let frame = try ServerProtobufFrameCodec.encode(request, frameVersion: version)
            let responses = try await stream.receive(FrameCodec.encode(frame, limits: limits))
            #expect(responses.count == 1)
            return try ServerProtobufFrameCodec.decode(FrameCodec.decodeExactlyOne(#require(responses.first), limits: limits))
        }
        var hello = IMEnvelope(); hello.requestID = 1
        hello.clientHello.supportedProtocolVersions = [UInt32(version)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        hello.clientHello.deviceID = try fixture.deviceID.requireWireBytes()
        _ = try await exchange(hello, version: 0)
        var auth = IMEnvelope(); auth.requestID = 2; auth.protocolVersion = UInt32(version)
        auth.authenticate.accessToken = "local-fixture"; auth.authenticate.deviceID = try fixture.deviceID.requireWireBytes()
        _ = try await exchange(auth, version: version)
        let delivered = Mutex<[Data]>([])
        await stream.setOutboundWriter { data in delivered.withLock { $0.append(data) } }
        let room = fixture.roomID, subject = UserID(uuid: UUID())
        switch kind {
        case "group": _ = try await registry.subscribeForegroundRoom(stream, connectionID: connectionID, roomID: room)
        case "presence": await registry.subscribePresence(stream, connectionID: connectionID, roomID: room, targetUserID: subject)
        default: try await registry.subscribeTyping(stream, connectionID: connectionID, roomID: room)
        }
        func publish() async {
            let expiry = fixture.now.addingTimeInterval(6)
            switch kind {
            case "group": break // Assert detail state separately from account receipt.
            case "presence": await registry.receivePresence(targetUserID: subject, isOnline: true, expiresAt: expiry)
            default: await registry.receiveTyping(.init(roomID: room, userID: subject, isTyping: true, expiresAt: expiry))
            }
        }
        func request(roomID: Data) -> IMEnvelope {
            var request = IMEnvelope(); request.requestID = 3; request.protocolVersion = UInt32(version)
            switch kind {
            case "group": request.groupEventUnsubscribe.roomID = roomID
            case "presence": request.unsubscribePresence.roomID = roomID
            default: request.unsubscribeTyping.roomID = roomID
            }
            return request
        }
        var expectedNotifications = 0
        for invalidRoom in [Data(), Data([0x20]), Data("room/invalid".utf8), Data(repeating: 0x61, count: 17)] {
            let rejected = try await exchange(request(roomID: invalidRoom), version: version)
            #expect(rejected.requestID == 3)
            #expect(rejected.error.code == "INVALID_ARGUMENT" && !rejected.error.retryable)
            #expect(await stream.isAuthenticated())
            await publish()
            if kind == "group" {
                let detail = await registry.activeForegroundGroupMetrics()
                #expect(detail.rooms == 1 && detail.viewers == 1)
            } else { expectedNotifications += 1 }
            #expect(delivered.withLock { $0.count } == expectedNotifications)
        }
        // Reusing the completed request ID also verifies the in-flight slot
        // was released after each argument error. Repeated cleanup is harmless.
        for _ in 0..<2 {
            let accepted = try await exchange(request(roomID: try room.requireWireBytes()), version: version)
            guard case .acknowledged? = accepted.body else {
                Issue.record("Expected successful unsubscribe acknowledgement")
                return
            }
            await publish()
            if kind == "group" {
                let detail = await registry.activeForegroundGroupMetrics()
                #expect(detail.rooms == 0 && detail.viewers == 0)
            }
            #expect(delivered.withLock { $0.count } == expectedNotifications)
        }
        #expect(await stream.isAuthenticated())
        try await stream.finish()
    }

    @Test("Personal timestamp validation distinguishes unsupported input from an unavailable server clock",
          arguments: [ConversationCapabilitiesStoreError.invalidTimestamp, .corruptPersistenceState])
    func personalTimestampErrorMapping(error: ConversationCapabilitiesStoreError) async throws {
        let fixture = try GatewayDomainFixture()
        let handler = makeGatewayDomainCommandHandler(
            conversationCapabilities: .init(store: GatewayPersonalTimestampFailure(error: error)), sync: fixture.syncService())
        var request = IMEnvelope()
        request.setConversationState.roomID = try fixture.roomID.requireWireBytes()
        request.setConversationState.firstSubmissionDeadlineMs=UInt64(Int64.max)
            request.setConversationState.operationID = UUID().wireBytes
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == (error == .invalidTimestamp ? "INVALID_ARGUMENT" : "UNAVAILABLE"))
        #expect(response.error.retryable == (error == .corruptPersistenceState))
    }





    @Test("database admission rejects overload with a stable retryable protocol error")
    func databaseAdmissionReturnsServerBusy() async throws {
        let fixture = try GatewayDomainFixture()
        let admission = DatabaseWorkAdmissionController(policy: .init(
            maximumForegroundWriteInFlight: 1,
            maximumInteractiveReadInFlight: 1,
            maximumSyncInFlight: 1,
            maximumForegroundWriteQueued: 1,
            maximumInteractiveReadQueued: 1,
            maximumSyncQueued: 1,
            timeout: .milliseconds(5)
        ))
        #expect(await admission.acquire(.foregroundWrite) == .admitted)
        #expect(await admission.acquire(.interactiveRead) == .admitted)
        let telemetry = InMemoryTelemetrySink()
        let handler = makeGatewayDomainCommandHandler(
            sync: fixture.syncService(),
            telemetry: telemetry,
            databaseWorkAdmission: admission
        )
        var request = IMEnvelope()
        request.getGroupRolePolicyBaseline.roomID = try fixture.roomID.requireWireBytes()

        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == "SERVER_BUSY")
        #expect(response.error.retryable)
        var baseline = IMEnvelope(); baseline.getGroupRolePolicyBaseline.roomID = try fixture.roomID.requireWireBytes()
        #expect(try await handler.handle(envelope: baseline, identity: fixture.identity).error.code == "SERVER_BUSY")
        var latest = IMEnvelope(); latest.roomLatestVisibleBatch.roomIds = [try fixture.roomID.requireWireBytes()]
        let latestBusy = try await handler.handle(envelope: latest, identity: fixture.identity)
        #expect(latestBusy.error.code == "SERVER_BUSY" && latestBusy.error.retryable)
        guard case .gatewayCommand(_, .getGroupRolePolicyBaseline, .rejected, .serverBusy, _) =
            await telemetry.events().first
        else {
            Issue.record("expected a privacy-safe server-busy metric")
            await admission.release(.foregroundWrite)
            await admission.release(.interactiveRead)
            return
        }
        await admission.release(.foregroundWrite)
        await admission.release(.interactiveRead)
    }

    @Test("room pulls preserve proven overload without relabeling unknown reads")
    func groupEventPullPreservesTypedBackpressure() async throws {
        let fixture = try GatewayDomainFixture()
        let failures: [(RoomCallFailure, Bool)] = [
            (.notAccepted(.overloaded), true), (.rolledBack(.overloaded), true),
            (.notAccepted(.unavailable), false), (.outcomeUnknown, false)
        ]
        for (failure, isOverload) in failures {
            let store = GatewayFailingGroupEventLogStore(failure: failure)
            let telemetry = InMemoryTelemetrySink()
            let handler = makeGatewayDomainCommandHandler(groupEventLog: .init(store: store),
                sync: fixture.syncService(), telemetry: telemetry, roomCommandsHostAdmitted: true)
            var request = IMEnvelope()
            request.groupEventPull.roomID = try fixture.roomID.requireWireBytes()
            request.groupEventPull.pageSize = 100
            let ordinary = try await handler.handle(envelope: request, identity: fixture.identity)
            #expect(ordinary.error.code == (isOverload ? "SERVER_BUSY" : "UNAVAILABLE"))
            #expect(ordinary.error.retryable)
            #expect(ordinary.error.retryAfterSeconds == (isOverload ? 1 : 0))

            guard case .gatewayCommand(_, .groupEventPull, .rejected, let rejection, _) = await telemetry.events().last else {
                Issue.record("expected rejected read telemetry")
                continue
            }
            #expect(rejection == (isOverload ? .serverBusy : .unavailable))
            #expect(await store.calls == 1)
        }
    }

    @Test("room-log pulls use the interactive-read reservation instead of send capacity")
    func groupEventPullUsesInteractiveReadAdmission() async throws {
        let fixture = try GatewayDomainFixture()
        let admission = DatabaseWorkAdmissionController(policy: .init(
            maximumForegroundWriteInFlight: 1,
            maximumInteractiveReadInFlight: 1,
            maximumSyncInFlight: 1,
            maximumForegroundWriteQueued: 1,
            maximumInteractiveReadQueued: 1,
            maximumSyncQueued: 1,
            // The queued reader must remain queued while the handler is
            // constructed and called, even under a loaded parallel test run.
            timeout: .seconds(5)
        ))
        #expect(await admission.acquire(.foregroundWrite) == .admitted)
        #expect(await admission.acquire(.interactiveRead) == .admitted)
        let queuedRead = Task { await admission.acquire(.interactiveRead) }
        while await admission.snapshot().interactiveReadQueued == 0 {
            await Task.yield()
        }
        let telemetry = InMemoryTelemetrySink()
        let handler = makeGatewayDomainCommandHandler(
            sync: fixture.syncService(),
            telemetry: telemetry,
            databaseWorkAdmission: admission
        )
        var request = IMEnvelope()
        request.groupEventPull = .init()
        request.groupEventPull.roomID = try fixture.roomID.requireWireBytes()
        request.groupEventPull.pageSize = 100

        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == "SERVER_BUSY")
        guard case .gatewayCommand(_, .groupEventPull, .rejected, .serverBusy, _) =
            await telemetry.events().first
        else {
            Issue.record("expected room-log pull telemetry instead of unsupported")
            await admission.release(.interactiveRead)
            if await queuedRead.value == .admitted {
                await admission.release(.interactiveRead)
            }
            await admission.release(.foregroundWrite)
            return
        }
        let snapshot = await admission.snapshot()
        #expect(snapshot.interactiveRead.queueFullRejections == 1)
        #expect(snapshot.foregroundWrite.rejectedRequests == 0)
        await admission.release(.interactiveRead)
        let queuedResult = await queuedRead.value
        #expect(queuedResult == .admitted)
        if queuedResult == .admitted {
            await admission.release(.interactiveRead)
        }
        await admission.release(.foregroundWrite)
    }

    @Test("cancelling admission wait propagates cancellation instead of server busy")
    func databaseAdmissionCancellationPropagates() async throws {
        let fixture = try GatewayDomainFixture()
        let admission = DatabaseWorkAdmissionController(policy: .init(
            maximumForegroundWriteInFlight: 1,
            maximumInteractiveReadInFlight: 1,
            maximumSyncInFlight: 1,
            maximumForegroundWriteQueued: 1,
            maximumInteractiveReadQueued: 1,
            maximumSyncQueued: 1,
            timeout: .seconds(1)
        ))
        #expect(await admission.acquire(.foregroundWrite) == .admitted)
        #expect(await admission.acquire(.interactiveRead) == .admitted)
        let handler = makeGatewayDomainCommandHandler(
            sync: fixture.syncService(),
            databaseWorkAdmission: admission
        )
        var request = IMEnvelope()
        request.getGroupRolePolicyBaseline.roomID = try fixture.roomID.requireWireBytes()

        let waiting = Task {
            try await handler.handle(envelope: request, identity: fixture.identity)
        }
        while await admission.snapshot().interactiveReadQueued == 0 {
            await Task.yield()
        }
        waiting.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiting.value
        }
        #expect(await admission.snapshot().interactiveRead.cancelledRequests == 1)
        await admission.release(.foregroundWrite)
        await admission.release(.interactiveRead)
    }

    @Test("domain unsubscribe controls do not wait for database admission", arguments: ["group", "presence", "typing"])
    func databaseAdmissionBypassesUnsubscribe(kind: String) async throws {
        let fixture = try GatewayDomainFixture()
        let admission = DatabaseWorkAdmissionController(policy: .init(
            maximumForegroundWriteInFlight: 1,
            maximumInteractiveReadInFlight: 1,
            maximumSyncInFlight: 1,
            maximumForegroundWriteQueued: 1,
            maximumInteractiveReadQueued: 1,
            maximumSyncQueued: 1,
            timeout: .milliseconds(5)
        ))
        #expect(await admission.acquire(.foregroundWrite) == .admitted)
        let handler = makeGatewayDomainCommandHandler(
            sync: fixture.syncService(),
            databaseWorkAdmission: admission
        )
        var request = IMEnvelope()
        switch kind {
        case "group": request.groupEventUnsubscribe.roomID = try fixture.roomID.requireWireBytes()
        case "presence": request.unsubscribePresence.roomID = try fixture.roomID.requireWireBytes()
        default: request.unsubscribeTyping.roomID = try fixture.roomID.requireWireBytes()
        }

        let response = try await handler.handle(
            envelope: request,
            identity: fixture.identity
        )
        if kind == "group" {
            #expect(response.error.code == "UNAVAILABLE")
            #expect(response.error.retryable)
        } else if case .some(.acknowledged) = response.body {
            // Presence and typing controls retain their own connection handling.
        } else {
            Issue.record("expected process-local unsubscribe success")
        }
        #expect(await admission.snapshot().foregroundWriteQueued == 0)
        await admission.release(.foregroundWrite)
    }

    @Test("snapshot rebuild reaches the sync store with the authenticated device")
    func forwardsSnapshotRebuild() async throws {
        let fixture = try GatewayDomainFixture()
        let received = Mutex<(UserID, DeviceID, Bool)?>(nil)
        let store = GatewayRejectingSyncStore(onPull: { userID, deviceID, requireSnapshot in
            received.withLock { $0 = (userID, deviceID, requireSnapshot) }
        })
        let handler = makeGatewayDomainCommandHandler(
            sync: .init(store: store)
        )
        var pull = IMEnvelope()
        pull.syncPull.localGeneration = 1
        pull.syncPull.appliedSequence = 0
        pull.syncPull.requireSnapshot = true
        let response = try await handler.handle(envelope: pull, identity: fixture.identity)
        #expect(response.error.code == "SYNC_TOKEN_INVALID")
        let request = try #require(received.withLock { $0 })
        #expect(request.0 == fixture.userID)
        #expect(request.1 == fixture.deviceID)
        #expect(request.2)
    }

    @Test("invalid sync state is returned as a stable protocol error")
    func syncStateErrors() async throws {
        let fixture = try GatewayDomainFixture()
        let handler = makeGatewayDomainCommandHandler(
            sync: .init(store: GatewayRejectingSyncStore())
        )
        var pull = IMEnvelope()
        pull.syncPull = .init()
        pull.syncPull.localGeneration = 1
        pull.syncPull.appliedSequence = 0
        pull.syncPull.syncToken = "expired-token"
        #expect(try await handler.handle(envelope: pull, identity: fixture.identity).error.code == "SYNC_TOKEN_INVALID")

        var acknowledge = IMEnvelope()
        acknowledge.syncAck = .init()
        acknowledge.syncAck.generation = 1
        acknowledge.syncAck.highestContiguousSequence = 4
        acknowledge.syncAck.syncReceipt = "expired-receipt"
        #expect(try await handler.handle(envelope: acknowledge, identity: fixture.identity).error.code == "SYNC_RECEIPT_INVALID")
    }

    @Test("Sync generations and sequences reject unsupported integers before storage and preserve valid boundaries",
          arguments: ["ack-generation", "ack-sequence", "manifest", "page", "snapshot-generation", "snapshot-sequence"])
    func syncRequestIntegerBoundaries(path: String) async throws {
        let fixture = try GatewayDomainFixture()
        let store = GatewaySyncBoundaryStore()
        let handler = makeGatewayDomainCommandHandler(
            sync: .init(store: store, now: { fixture.now }))
        let sequencePath = path.hasSuffix("sequence")
        func request(_ value: UInt64) throws -> IMEnvelope {
            let generation: UInt64 = sequencePath ? 1 : value
            let sequence: UInt64 = sequencePath ? value : 0
            var result = IMEnvelope()
            switch path {
            case "ack-generation", "ack-sequence":
                result.syncAck.generation = generation
                result.syncAck.highestContiguousSequence = sequence
                result.syncAck.syncReceipt = "boundary-receipt"
            case "manifest":
                result.syncSnapshot.generation = generation
                result.syncSnapshot.snapshotID = try store.snapshotID.requireWireBytes()
            case "page":
                result.snapshotPagePull.generation = generation
                result.snapshotPagePull.snapshotID = try store.snapshotID.requireWireBytes()
                result.snapshotPagePull.rootDigest = try SnapshotV3Digest.hexToWireBytes(TestWirePayloads.validHexDigest)
            default:
                result.snapshotAck.generation = generation
                result.snapshotAck.baseUserSyncSequence = sequence
                result.snapshotAck.snapshotID = try store.snapshotID.requireWireBytes()
                result.snapshotAck.snapshotReceipt = "boundary-receipt"
            }
            return result
        }
        let invalid: [UInt64] = (sequencePath ? [] : [0]) + [UInt64(Int64.max) + 1, UInt64.max]
        let valid: [UInt64] = (sequencePath ? [0] : []) + [1, UInt64(Int64.max)]
        var expectedCalls = 0
        for value in valid {
            // Repeat invalid inputs before each valid boundary to cover the
            // same service instance both before and after successful calls.
            for bad in invalid {
                let response = try await handler.handle(envelope: try request(bad), identity: fixture.identity)
                #expect(response.error.code == "INVALID_ARGUMENT" && !response.error.retryable)
                #expect(await store.calls == expectedCalls)
            }
            let response = try await handler.handle(envelope: try request(value), identity: fixture.identity)
            #expect(response.error.code.isEmpty)
            expectedCalls += 1
            #expect(await store.calls == expectedCalls)
            #expect(await store.lastGeneration == (sequencePath ? 1 : value))
            if sequencePath { #expect(await store.lastSequence == value) }
        }
    }

    @Test("Sync response failures use stable protocol errors and recover after storage becomes available",
          arguments: [SyncStoreError.syncLogSequenceGap, .snapshotCheckpointUnavailable, .syncRecordTooLarge])
    func syncResponseFailureRecovery(error: SyncStoreError) async throws {
        let fixture = try GatewayDomainFixture()
        let store = GatewayRecoveringSyncStore(failure: error)
        let handler = makeGatewayDomainCommandHandler(
            sync: .init(store: store, now: { fixture.now }))
        var request = IMEnvelope()
        request.syncPull.localGeneration = 1
        request.syncPull.appliedSequence = 0
        request.syncPull.maxRecords = 10
        request.syncPull.requireSnapshot = error == .snapshotCheckpointUnavailable
        for _ in 0..<2 {
            let response = try await handler.handle(envelope: request, identity: fixture.identity)
            #expect(response.error.code == (error == .syncRecordTooLarge ? "SYNC_RECORD_TOO_LARGE" : "UNAVAILABLE"))
            #expect(response.error.retryable == (error != .syncRecordTooLarge))
            #expect(response.error.retryAfterSeconds == 0)
            #expect(response.body == .error(response.error))
        }
        await store.recover()
        let recovered = try await handler.handle(envelope: request, identity: fixture.identity)
        if request.syncPull.requireSnapshot {
            #expect(recovered.error.code == "RESET_PREPARING" && recovered.error.retryable)
            #expect(recovered.error.retryAfterSeconds == 1)
        } else {
            #expect(recovered.body == .syncBatch(recovered.syncBatch) && recovered.error.code.isEmpty)
            #expect(recovered.syncBatch.generation == 1 && recovered.syncBatch.records.isEmpty)
            #expect(recovered.syncBatch.nextSyncToken == "recovered-token")
            #expect(recovered.syncBatch.syncReceipt == "recovered-receipt" && !recovered.syncBatch.hasMore_p)
        }
        #expect(await store.calls == 3)
    }

    @Test("tail pages preserve the scanned edges after membership filtering", arguments: [false, true])
    func filteredTailCoverage(truncate: Bool) async throws {
        let fixture = try GatewayDomainFixture()
        let room = fixture.roomID
        let entries = try (2...9).map { value in
            let sequence = UInt64(value)
            return try GroupEventLogEntry(sourceEventID: .init(uuid: UUID()), roomSequence: sequence,
                projectionKind: "message", payload: TestWirePayloads.roomAcceptedData(
                    roomID: room.uuidValue!, roomSequence: sequence, text: String(repeating: "x", count: 700)))
        }
        let store = try GatewaySizedGroupEventLogStore(
            page: .init(roomID: room, events: entries, nextRoomSequence: 10, hasMore: false),
            tail: .init(roomID: room, events: entries, oldestReturnedSequence: 1, newestReturnedSequence: 10,
                        headRoomSequence: 12, hasOlder: false, logTrimmedThroughRoomSequence: 0))
        let handler = makeGatewayDomainCommandHandler(groupEventLog: .init(store: store), sync: fixture.syncService(),
                                                       maximumGroupEventPagePayloadBytes: truncate ? 2_048 : 16_384)
        var request = IMEnvelope()
        request.groupEventTailPull.roomID = try room.requireWireBytes()
        request.groupEventTailPull.beforeRoomSequence = 11
        request.groupEventTailPull.pageSize = 10
        let page = try await handler.handle(envelope: request, identity: fixture.identity).groupEventTailPage
        #expect(page.headRoomSequence == 12 && page.newestReturnedSequence == 10)
        #expect(page.hasOlder_p == truncate)
        if truncate {
            #expect(page.events.count < entries.count)
            #expect(page.oldestReturnedSequence == page.events.first?.roomSequence)
        } else {
            #expect(page.events.count == entries.count)
            #expect(page.oldestReturnedSequence == 1)
        }
    }

    @Test("room-log pulls trim a valid page to the exact gateway payload budget")
    func groupEventPullRespectsGatewayPayloadBudget() async throws {
        let fixture = try GatewayDomainFixture()
        let roomID = fixture.roomID
        let entries = try (1...8).map { sequence in
            try GroupEventLogEntry(
                sourceEventID: try .init(String(format: "00000000-0000-0000-0000-%012d", sequence)),
                roomSequence: UInt64(sequence),
                projectionKind: "message",
                payload: try TestWirePayloads.roomAcceptedData(
                    roomID: roomID.uuidValue!,
                    roomSequence: UInt64(sequence),
                    text: String(repeating: "x", count: 700)
                )
            )
        }
        let handler = makeGatewayDomainCommandHandler(
            groupEventLog: .init(store: GatewaySizedGroupEventLogStore(
                page: try .init(roomID: roomID, events: entries, nextRoomSequence: 8, hasMore: false)
            )),
            sync: fixture.syncService(),
            maximumGroupEventPagePayloadBytes: 2_048
        )
        var request = IMEnvelope()
        request.groupEventPull = .init()
        request.groupEventPull.roomID = try roomID.requireWireBytes()
        request.groupEventPull.pageSize = 8

        var response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.groupEventPage.events.count > 0)
        #expect(response.groupEventPage.events.count < entries.count)
        #expect(response.groupEventPage.hasMore_p)
        #expect(response.groupEventPage.nextRoomSequence == response.groupEventPage.events.last?.roomSequence)

        response.requestID = .max
        response.protocolVersion = IMProtocolVersion.current
        let payload = try ServerProtobufFrameCodec.encode(
            response,
            frameVersion: UInt8(IMProtocolVersion.current)
        ).payload
        #expect(payload.count <= 2_048)
    }

    @Test("room-log pulls surface an unencodable durable event as a stable error")
    func groupEventPullReportsUnencodableEvent() async throws {
        let fixture = try GatewayDomainFixture()
        let oversizedEvent = try GroupEventLogEntry(
            sourceEventID: try .init("00000000-0000-0000-0000-000000000001"),
            roomSequence: 1,
            projectionKind: "message",
            payload: try TestWirePayloads.roomAcceptedData(
                roomID: fixture.roomID.uuidValue!,
                roomSequence: 1,
                text: String(repeating: "x", count: 2_500)
            )
        )
        let handler = makeGatewayDomainCommandHandler(
            groupEventLog: .init(store: GatewaySizedGroupEventLogStore(
                page: try .init(roomID: fixture.roomID, events: [oversizedEvent], nextRoomSequence: 1, hasMore: false)
            )),
            sync: fixture.syncService(),
            maximumGroupEventPagePayloadBytes: 2_048
        )
        var request = IMEnvelope()
        request.groupEventPull = .init()
        request.groupEventPull.roomID = try fixture.roomID.requireWireBytes()
        request.groupEventPull.pageSize = 1

        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == "GROUP_EVENT_TOO_LARGE")
        #expect(!response.error.retryable)
    }

    @Test("domain handler cannot bypass the connection registry with a database subscription")
    func groupEventSubscriptionRequiresRegistry() async throws {
        let fixture = try GatewayDomainFixture()
        let store = GatewayGroupEventLogStore()
        let handler = makeGatewayDomainCommandHandler(
            groupEventLog: .init(store: store),
            sync: fixture.syncService()
        )
        var request = IMEnvelope(); request.groupEventSubscribe = .init()
        request.groupEventSubscribe.roomID = try fixture.roomID.requireWireBytes()
        request.groupEventSubscribe.afterRoomSequence = 77

        let response = try await handler.handle(envelope: request, identity: fixture.identity)

        #expect(response.error.code == "UNAVAILABLE")
        #expect(response.error.retryable)
        #expect(await store.actor() == nil)
    }

    @Test("member directory owner changes request a fresh page")
    func membershipDirectoryOwnerChangeRestartsPagination() async throws {
        let fixture = try GatewayDomainFixture()
        let handler = makeGatewayDomainCommandHandler(
            membershipDirectory: .init(store: GatewayMovedMembershipDirectory()), sync: fixture.syncService())
        var request = IMEnvelope(); request.listRoomMembers = .init()
        request.listRoomMembers.roomID = try fixture.roomID.requireWireBytes()
        request.listRoomMembers.pageSize = 100
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == "REVISION_CONFLICT")
        #expect(response.error.retryable)
    }

    @Test("member directory takes its requester only from the authenticated session")
    func membershipDirectoryUsesAuthenticatedActor() async throws {
        let fixture = try GatewayDomainFixture()
        let store = GatewayMembershipDirectoryStore()
        let handler = makeGatewayDomainCommandHandler(
            membershipDirectory: .init(store: store),
            sync: fixture.syncService()
        )
        var request = IMEnvelope(); request.listRoomMembers = .init()
        request.listRoomMembers.roomID = try fixture.roomID.requireWireBytes()
        request.listRoomMembers.pageSize = 100

        let response = try await handler.handle(envelope: request, identity: fixture.identity)

        #expect(response.roomMembersPage.roomID == fixture.roomID.wireBytes)
        #expect(response.roomMembersPage.actorRole == .owner)
        #expect(response.roomMembersPage.members.count == 1)
        #expect(response.roomMembersPage.members.first?.userID == fixture.userID.wireBytes)
        let member = try #require(response.roomMembersPage.members.first)
        let serialized = try #require(JSONSerialization.jsonObject(with: member.jsonUTF8Data()) as? [String: Any])
        #expect(Set(serialized.keys) == ["userId", "role"])
        #expect(await store.actor() == fixture.userID)
    }







    @Test("receipt owner change returns retryable unavailability", arguments: ["record", "readers"])
    func readReceiptOwnerChangeIsRetryable(_ kind: String) async throws {
        let fixture = try GatewayDomainFixture()
        let store = GatewayOwnerChangedReadReceiptStore()
        let handler = makeGatewayDomainCommandHandler(
            readReceipt: .init(store: store), sync: fixture.syncService())
        var request = IMEnvelope()
        if kind == "record" {
            request.recordReadReceipt.roomID = try fixture.roomID.requireWireBytes()
            request.recordReadReceipt.operationID = UUID(uuidString: "00000000-0000-0000-0000-000000000027")!.wireBytes
            request.recordReadReceipt.readThroughRoomSequence = 1
        } else {
            request.listReadReceiptReaders.roomID = try fixture.roomID.requireWireBytes()
            request.listReadReceiptReaders.messageID = UUID(uuidString: "00000000-0000-0000-0000-000000000028")!.wireBytes
            request.listReadReceiptReaders.pageSize = 10
        }
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == "UNAVAILABLE" && response.error.retryable)
        #expect(await store.calls() == [kind])
    }







}

private actor GatewayMessageSendOperationProbe: GatewayMessageSendOperationHandling {
    let managesForegroundWriteAdmission = true
    private(set) var submitted: MessageSendOperationCommand?
    private(set) var recovered: MessageSendOperationRecoveryRequest?
    private(set) var submissionCount = 0
    private(set) var recoveryCount = 0

    func sendOperation(_ command: MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult {
        submitted = command
        submissionCount += 1
        return .unresolved
    }

    func recoverSendOperation(_ request: MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult {
        recovered = request
        recoveryCount += 1
        return .unresolved
    }
}

private actor GatewaySharedSendOperationStore {
    private var receipt: MessageSendOperationReceipt?
    private(set) var executions = 0

    func invoke(_ request: RoomRequest, actor: UserID) throws -> RoomResponse {
        guard case .messaging(let command) = request else { throw RoomCallFailure.outcomeUnknown }
        switch command {
        case .sendOperation(let operation):
            guard try operation.identity.accountID == actor else { throw RoomCallFailure.outcomeUnknown }
            if receipt == nil {
                executions += 1
                receipt = try .init(identity: operation.identity, fingerprint: operation.fingerprint,
                    outcome: .accepted(.init(messageID: .init(uuid: UUID()), roomSequence: 1)),
                    resolvedAtMilliseconds: 1_750_000_000_000)
            }
            return .messaging(.sendOperation(.receipt(receipt!)))
        case .recoverSendOperation(let recovery):
            guard recovery.identity.accountID == actor else { throw RoomCallFailure.outcomeUnknown }
            return .messaging(.sendOperation(receipt.map { .receipt($0) } ?? .unresolved))
        default:
            throw RoomCallFailure.outcomeUnknown
        }
    }
}


extension GatewayDomainCommandHandlerTests {
    @Test("read receipt transport contains only reader IDs and preserves the authenticated actor")
    func receiptDirectoryContainsNoProfileContent() async throws {
        let fixture = try GatewayDomainFixture(), source = GatewayReceiptIDStore()
        let handler = makeGatewayDomainCommandHandler(
            readReceipt: .init(store: source), sync: fixture.syncService())
        var request = IMEnvelope(); request.listReadReceiptReaders = .init()
        request.listReadReceiptReaders.roomID = try fixture.roomID.requireWireBytes()
        request.listReadReceiptReaders.messageID = UUID().wireBytes
        request.listReadReceiptReaders.pageSize = 50
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        let reader = try #require(response.readReceiptReadersPage.readers.first)
        let fields = try #require(JSONSerialization.jsonObject(with: reader.jsonUTF8Data()) as? [String: Any])
        #expect(Set(fields.keys) == ["userId"])
        #expect(await source.actor == fixture.userID)
        request.listReadReceiptReaders.cursor = String(repeating: "a", count: 513)
        let invalid = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(invalid.error.code == "INVALID_ARGUMENT")
        #expect(await source.calls == 1)
    }
}

private actor GatewayReceiptIDStore: ReadReceiptStore {
    private(set) var actor: UserID?
    private(set) var calls = 0
    func record(command: RecordReadReceiptCommand, now: Date) throws -> ReadReceiptOutcome { throw CancellationError() }
    func setPreferences(command: SetReadReceiptPreferencesCommand, now: Date) throws -> SetReadReceiptPreferencesOutcome { throw CancellationError() }
    func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID, cursor: String?, pageSize: Int) throws -> ReadReceiptReadersPage {
        actor = actorUserID; calls += 1
        return try .init(roomID: roomID, messageID: messageID, readers: [.init(userID: .init(uuid: UUID()))], nextCursor: nil)
    }
}

private struct GatewayResponseAuthenticator: GatewayAuthenticator {
    let userID: UserID
    func authenticateSession(accessToken _: String, deviceID _: DeviceID) -> GatewayAuthentication {
        .init(userID: userID, expiresAt: nil)
    }
}

private actor GatewayAccountStartProbe: AccountRoomChangesStarting {
    let epoch = UUID()
    let authorityPending: Bool
    init(authorityPending: Bool = false) { self.authorityPending = authorityPending }
    private(set) var connectionID: UUID?
    private(set) var userID: UserID?
    func startAccountRoomChanges(connectionID: UUID, userID: UserID) async throws -> String {
        self.connectionID = connectionID
        self.userID = userID
        if authorityPending { throw RealtimePublicationBackpressure.receiverQueue }
        return epoch.uuidString
    }
}

private actor GatewayRecoveryProbe: RoomRecoveryCommandHandling {
    private(set) var actor: UserID?
    let failure: RoomRecoveryReadError?
    init(failure: RoomRecoveryReadError? = nil) { self.failure = failure }
    func list(_ request: IMUserRoomDirectoryList, actorUserID: UserID) async throws -> IMEnvelope {
        actor = actorUserID
        if let failure { throw failure }
        var response = IMEnvelope()
        response.userRoomDirectoryPage = .init()
        return response
    }
    func batch(_ request: IMRoomLatestVisibleBatch, actorUserID: UserID) async throws -> IMEnvelope {
        actor = actorUserID
        if let failure { throw failure }
        var response = IMEnvelope()
        response.roomLatestVisibleBatchResult = .init()
        return response
    }
    func batch(_ request: IMRoomSyncStateBatch, actorUserID: UserID) async throws -> IMEnvelope {
        actor = actorUserID
        if let failure { throw failure }
        var response = IMEnvelope()
        response.roomSyncStateBatchResult = .init()
        return response
    }
}

private struct GatewayDomainFixture: Sendable {
    let roomID = try! RoomID("00000000-0000-0000-0000-000000000011")
    let userID = try! UserID("00000000-0000-0000-0000-000000000012")
    let deviceID = try! DeviceID("00000000-0000-0000-0000-000000000013")
    let clientMessageID = try! ClientMessageID("00000000-0000-0000-0000-000000000014")
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile: RoomCapacityProfile
    let roomState: RoomCommandState
    let shardState: ShardAdmissionState

    init() throws {
        profile = try .init(maxEligibleMembers: 10, maxCommandsPerWindow: 10,    retryAfterSeconds: 7)
        roomState = try .init(roomID: roomID, nextRoomSequence: 1, admission: .init(eligibleMemberCount: 3, commandWindow: .init(limit: 10)))
        shardState = try .init(lease: .init(id: try .init("00000000-0000-0000-0000-000000000015"), generation: 1, validUntil: now.addingTimeInterval(60), commandWindow: .init(limit: 10)))
    }

    var identity: AuthenticatedConnection { .init(userID: userID, deviceID: deviceID, capabilityProfile: "base") }

    func sendService(store: any RoomWriteStore) -> SendMessageService {
        SendMessageService(store: store, capacityProfile: try! .init(id: "standard", limits: profile), limits: try! .init(maxUTF8Bytes: 16), now: { now })
    }

    func syncService() -> SyncService { .init(store: GatewayRejectingSyncStore()) }
}

private actor GatewaySnapshotClockStore: SyncStore {
    let snapshotID = SnapshotID(uuid: UUID())
    var calls = 0
    private var retryAfter: Double?
    private var expiresAt: Date

    init(retryAfter: Double? = nil, expiresAt: Date = Date(timeIntervalSince1970: 0)) {
        self.retryAfter = retryAfter
        self.expiresAt = expiresAt
    }

    func setRetryAfter(_ value: Double) { retryAfter = value }
    func setExpiry(_ value: Date) { expiresAt = value }

    func pull(userID _: UserID, deviceID _: DeviceID, syncToken _: SyncToken?, maxRecords _: Int, position: PersonalSyncPosition, requireSnapshot _: Bool, now _: Date) -> SyncPullResult {
        calls += 1
        if let retryAfter { return .resetPreparing(snapshotID: snapshotID, generation: 1, retryAfter: retryAfter) }
        return .resetRequired(snapshotID: snapshotID, generation: 1, baseSequence: 7, expiresAt: expiresAt)
    }

    func fetchSnapshotManifest(userID _: UserID, deviceID _: DeviceID, snapshotID: SnapshotID, generation: UInt64, now _: Date) throws -> SnapshotManifest {
        calls += 1
        return try .init(snapshotID: snapshotID, generation: generation, baseSequence: 7,
            rootDigest: TestWirePayloads.validHexDigest, schemaVersion: SnapshotProjectionV3Codec.schemaVersion, capabilityProfile: "base",
            pageCount: 0, totalItems: 0, totalBytes: 0,
            nextSyncToken: .init("fixture-sync-token"), receipt: .init("fixture-sync-receipt"), expiresAt: expiresAt)
    }

    func acknowledge(userID _: UserID, deviceID _: DeviceID, generation _: UInt64, highestContiguousSequence _: UInt64, receipt _: SyncReceipt, now _: Date) throws {
        throw CancellationError()
    }
    func fetchSnapshotPage(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation _: UInt64, rootDigest _: String, index _: UInt32, now _: Date) throws -> SnapshotPage {
        throw CancellationError()
    }
    func acknowledgeSnapshot(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation _: UInt64, baseSequence _: UInt64, receipt _: SyncReceipt, now _: Date) throws {
        throw CancellationError()
    }
}

private struct GatewayRejectingSyncStore: SyncStore {
    var onPull: @Sendable (UserID, DeviceID, Bool) -> Void = { _, _, _ in }

    func pull(userID: UserID, deviceID: DeviceID, syncToken _: SyncToken?, maxRecords _: Int, position: PersonalSyncPosition, requireSnapshot: Bool, now _: Date) async throws -> SyncPullResult {
        onPull(userID, deviceID, requireSnapshot)
        throw SyncStoreError.invalidOrExpiredSyncToken
    }

    func acknowledge(userID _: UserID, deviceID _: DeviceID, generation _: UInt64, highestContiguousSequence _: UInt64, receipt _: SyncReceipt, now _: Date) async throws {
        throw SyncStoreError.invalidOrExpiredSyncReceipt
    }

    func fetchSnapshotManifest(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation _: UInt64, now _: Date) async throws -> SnapshotManifest {
        throw SyncStoreError.snapshotExpiredOrInvalid
    }
    func fetchSnapshotPage(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation _: UInt64, rootDigest _: String, index _: UInt32, now _: Date) async throws -> SnapshotPage {
        throw SyncStoreError.snapshotExpiredOrInvalid
    }
    func acknowledgeSnapshot(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation _: UInt64, baseSequence _: UInt64, receipt _: SyncReceipt, now _: Date) async throws {}
}

private actor GatewaySyncBoundaryStore: SyncStore {
    let snapshotID = SnapshotID(uuid: UUID())
    var calls = 0
    var lastGeneration: UInt64?
    var lastSequence: UInt64?

    private func record(generation: UInt64, sequence: UInt64? = nil) throws {
        calls += 1
        lastGeneration = generation
        lastSequence = sequence
        // Mirror the persistence range so the test also catches a request
        // error being misreported as a retryable server failure.
        guard Int64(exactly: generation) != nil,
              sequence.map({ Int64(exactly: $0) != nil }) ?? true else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        guard generation > 0 else { throw SyncStoreError.generationMismatch }
    }
    func pull(userID _: UserID, deviceID _: DeviceID, syncToken _: SyncToken?, maxRecords _: Int, position: PersonalSyncPosition, requireSnapshot _: Bool, now _: Date) throws -> SyncPullResult { throw CancellationError() }
    func acknowledge(userID _: UserID, deviceID _: DeviceID, generation: UInt64, highestContiguousSequence: UInt64, receipt _: SyncReceipt, now _: Date) throws {
        try record(generation: generation, sequence: highestContiguousSequence)
    }
    func fetchSnapshotManifest(userID _: UserID, deviceID _: DeviceID, snapshotID: SnapshotID, generation: UInt64, now: Date) throws -> SnapshotManifest {
        try record(generation: generation)
        return try .init(snapshotID: snapshotID, generation: generation, baseSequence: 0, rootDigest: TestWirePayloads.validHexDigest,
            schemaVersion: SnapshotProjectionV3Codec.schemaVersion, capabilityProfile: "base", pageCount: 1,
            totalItems: 1, totalBytes: 4, nextSyncToken: .init("boundary-token"), receipt: .init("boundary-receipt"),
            expiresAt: now.addingTimeInterval(60))
    }
    func fetchSnapshotPage(userID _: UserID, deviceID _: DeviceID, snapshotID: SnapshotID, generation: UInt64, rootDigest: String, index: UInt32, now _: Date) throws -> SnapshotPage {
        try record(generation: generation)
        let key = try SnapshotProjectionKey(projectionKind: "relationship", entityKey: "boundary-peer")
        return .init(snapshotID: snapshotID, generation: generation, rootDigest: rootDigest, index: index,
            firstKey: key, lastKey: key, itemCount: 1, digest: TestWirePayloads.alternateHexDigest, payload: Data("page".utf8))
    }
    func acknowledgeSnapshot(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation: UInt64, baseSequence: UInt64, receipt _: SyncReceipt, now _: Date) throws {
        try record(generation: generation, sequence: baseSequence)
    }
}

private actor GatewayRecoveringSyncStore: SyncStore {
    private var failure: SyncStoreError?
    var calls = 0

    init(failure: SyncStoreError) { self.failure = failure }
    func recover() { failure = nil }

    func pull(userID _: UserID, deviceID _: DeviceID, syncToken _: SyncToken?, maxRecords _: Int, position: PersonalSyncPosition, requireSnapshot: Bool, now _: Date) throws -> SyncPullResult {
        calls += 1
        if let failure { throw failure }
        if requireSnapshot { return .resetPreparing(snapshotID: .init(uuid: UUID()), generation: 2, retryAfter: 1) }
        return try .ready(generation: 1, records: [], nextSyncToken: .init("recovered-token"), receipt: .init("recovered-receipt"), hasMore: false)
    }
    func acknowledge(userID _: UserID, deviceID _: DeviceID, generation _: UInt64, highestContiguousSequence _: UInt64, receipt _: SyncReceipt, now _: Date) throws {
        throw CancellationError()
    }
    func fetchSnapshotManifest(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation _: UInt64, now _: Date) throws -> SnapshotManifest {
        throw CancellationError()
    }
    func fetchSnapshotPage(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation _: UInt64, rootDigest _: String, index _: UInt32, now _: Date) throws -> SnapshotPage {
        throw CancellationError()
    }
    func acknowledgeSnapshot(userID _: UserID, deviceID _: DeviceID, snapshotID _: SnapshotID, generation _: UInt64, baseSequence _: UInt64, receipt _: SyncReceipt, now _: Date) throws {
        throw CancellationError()
    }
}

private struct GatewayPersonalTimestampFailure: ConversationCapabilitiesStore {
    let error: ConversationCapabilitiesStoreError
    func recover(actorUserID:UserID,request:PersonalPreferenceRecoveryRequest,now:Date) async throws -> PersonalPreferenceRecoveryResult { throw error }
    func setConversationState(actorUserID: UserID, command: ConversationStateCommand, now: Date) async throws -> PersonalPreferenceReceipt { throw error }
}

/// 会话摘要假存储：记录调用者与游标，按构造时给定的单行摘要回答。
///
/// 只要给出水位就返回 `hasMore`，用于验证网关确实把下一页游标发了出去。


private actor GatewayMembershipDirectoryStore: RoomMembershipDirectoryStore {
    private var capturedActor: UserID?

    func list(_ request: RoomMembershipDirectoryRequest) throws -> RoomMembershipDirectoryPage {
        capturedActor = request.actorUserID
        return .init(
            roomID: request.roomID,
            membershipRevision: 4,
            actorRole: .owner,
            entries: [
                .init(
                    userID: request.actorUserID,
                    role: .owner,
                    publicIdentity: try! .init(userID: request.actorUserID, handle: .init("owner_1"), displayName: "群主", accountKind: .regular)
                )
            ],
            nextCursor: nil
        )
    }

    func actor() -> UserID? { capturedActor }
}





private actor GatewayGroupEventLogStore: GroupEventLogStore {
    private var capturedActor: UserID?

    func pull(roomID: RoomID, actorUserID: UserID, afterRoomSequence: UInt64, pageSize: Int) throws -> GroupEventLogPage {
        try .init(roomID: roomID, events: [], nextRoomSequence: afterRoomSequence, hasMore: false)
    }

    func subscribe(roomID: RoomID, actorUserID: UserID) throws -> GroupEventSubscription {
        capturedActor = actorUserID
        return try .init(roomID: roomID, highWatermark: 91)
    }

    func actor() -> UserID? { capturedActor }
}

private struct GatewaySizedGroupEventLogStore: GroupEventLogStore {
    let page: GroupEventLogPage
    var tail: GroupEventTailLogPage?

    func pullTail(roomID _: RoomID, actorUserID _: UserID, beforeRoomSequence _: UInt64, pageSize _: Int) async throws -> GroupEventTailLogPage {
        try #require(tail)
    }

    func pull(roomID _: RoomID, actorUserID _: UserID, afterRoomSequence _: UInt64, pageSize _: Int) async throws -> GroupEventLogPage {
        page
    }

    func subscribe(roomID: RoomID, actorUserID _: UserID) async throws -> GroupEventSubscription {
        try .init(roomID: roomID, highWatermark: page.nextRoomSequence)
    }
}





extension GatewayDomainCommandHandlerTests {
    @Test("RoomRef Gateway call leaves the sole read permit for Host SQL")
    func roomRefGatewayAndHostShareControllerWithoutDeadlock() async throws {
        let fixture = try GatewayDomainFixture()
        let admission = DatabaseWorkAdmissionController(policy: .init(
            maximumForegroundWriteInFlight: 1,
            maximumInteractiveReadInFlight: 1,
            maximumSyncInFlight: 1,
            maximumForegroundWriteQueued: 1,
            maximumInteractiveReadQueued: 1,
            maximumSyncQueued: 1,
            timeout: .milliseconds(40)))
        // Fill the other foreground reservation: a Gateway read permit would
        // consume the sole remaining slot and strand its own Host SQL call.
        #expect(await admission.acquire(.foregroundWrite) == .admitted)
        let reader = GatewayHostAdmittedPolicyReader(admission: admission)
        let handler = makeGatewayDomainCommandHandler(
            groupRolePolicyBaseline: reader, sync: fixture.syncService(),
            databaseWorkAdmission: admission, roomCommandsHostAdmitted: true)
        var request = IMEnvelope()
        request.getGroupRolePolicyBaseline.roomID = try fixture.roomID.requireWireBytes()
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.groupRolePolicyBaseline.roomID == fixture.roomID.wireBytes)
        #expect(await reader.calls == 1)
        let snapshot = await admission.snapshot()
        #expect(snapshot.interactiveRead.admittedRequests == 1)
        #expect(snapshot.interactiveRead.inFlight == 0)
        await admission.release(.foregroundWrite)
    }

    @Test("production Gateway still admits local user-directory control reads")
    func hostAdmittedRoomModeKeepsControlAdmission() async throws {
        let fixture = try GatewayDomainFixture()
        let admission = DatabaseWorkAdmissionController(policy: .init(
            maximumForegroundWriteInFlight: 1, maximumInteractiveReadInFlight: 1,
            maximumSyncInFlight: 1, maximumForegroundWriteQueued: 1,
            maximumInteractiveReadQueued: 1, maximumSyncQueued: 1,
            timeout: .milliseconds(20)))
        #expect(await admission.acquire(.foregroundWrite) == .admitted)
        #expect(await admission.acquire(.interactiveRead) == .admitted)
        let handler = makeGatewayDomainCommandHandler(
            sync: fixture.syncService(), databaseWorkAdmission: admission,
            roomCommandsHostAdmitted: true)
        var request = IMEnvelope()
        request.userRoomDirectoryList.pageSize = 10
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        #expect(response.error.code == "SERVER_BUSY")
        await admission.release(.interactiveRead)
        await admission.release(.foregroundWrite)
    }

    @Test("policy baseline uses authenticated identity and emits both roles including empty")
    func groupRolePolicyBaselineWire() async throws {
        let fixture = try GatewayDomainFixture()
        let reader = GatewayPolicyBaselineReader(scenario: "valid")
        let handler = makeGatewayDomainCommandHandler( groupRolePolicyBaseline: reader, sync: fixture.syncService())
        var request = IMEnvelope(); request.requestID = 10; request.protocolVersion = IMProtocolVersion.current
        request.getGroupRolePolicyBaseline.roomID = try fixture.roomID.requireWireBytes()
        let decoded = try ServerProtobufFrameCodec.decode(ServerProtobufFrameCodec.encode(request, frameVersion: UInt8(IMProtocolVersion.current)))
        let response = try await handler.handle(envelope: decoded, identity: fixture.identity)
        #expect(response.groupRolePolicyBaseline.roomID == fixture.roomID.wireBytes)
        #expect(response.groupRolePolicyBaseline.permissionRevision == 4)
        #expect(response.groupRolePolicyBaseline.membershipRevision == 0)
        #expect(response.groupRolePolicyBaseline.policies.map(\.role) == [.admin, .member])
        #expect(response.groupRolePolicyBaseline.policies[0].permissions == [.inviteMembers])
        #expect(response.groupRolePolicyBaseline.policies[1].permissions.isEmpty)
        #expect(await reader.calls() == [.init(room: fixture.roomID, actor: fixture.userID)])
    }

    @Test("policy baseline failures have stable protocol errors", arguments: ["forbidden", "notFound", "ownerChanged", "unavailable", "wrongRoom", "invalid"])
    func groupRolePolicyBaselineErrors(scenario: String) async throws {
        let fixture = try GatewayDomainFixture()
        let reader = GatewayPolicyBaselineReader(scenario: scenario)
        let handler = makeGatewayDomainCommandHandler( groupRolePolicyBaseline: reader, sync: fixture.syncService())
        var request = IMEnvelope(); request.getGroupRolePolicyBaseline.roomID = scenario == "invalid" ? Data("invalid".utf8) : try fixture.roomID.requireWireBytes()
        let response = try await handler.handle(envelope: request, identity: fixture.identity)
        let code = switch scenario { case "forbidden": "FORBIDDEN"; case "notFound": "NOT_FOUND"; case "ownerChanged": "ROOM_OWNER_CHANGED"; case "invalid": "INVALID_ARGUMENT"; default: "UNAVAILABLE" }
        #expect(response.error.code == code)
        #expect(response.error.retryable == ["ownerChanged", "unavailable", "wrongRoom"].contains(scenario))
        if scenario == "invalid" { #expect(await reader.calls().isEmpty) }
    }
}

private actor GatewayHostAdmittedPolicyReader: GroupRolePolicyBaselineReading {
    let admission: DatabaseWorkAdmissionController
    private(set) var calls = 0
    init(admission: DatabaseWorkAdmissionController) { self.admission = admission }

    func readRolePolicyBaseline(roomID: RoomID, actorUserID: UserID) async throws -> GroupRolePolicyBaseline {
        try await withAdmittedRoomDatabaseWork(admission, workClass: .interactiveRead,
            callerDeadline: .now + .milliseconds(200)) {
            await self.recordCall()
            return try GroupRolePolicyBaseline(roomID: roomID, permissionRevision: 4,
                membershipRevision: 0, roomSequence: 9,
                adminPermissions: [.inviteMembers], memberPermissions: [])
        }
    }

    private func recordCall() { calls += 1 }
}

private actor GatewayPolicyBaselineReader: GroupRolePolicyBaselineReading {
    struct Call: Equatable { let room: RoomID; let actor: UserID }
    let scenario: String
    private var values: [Call] = []
    init(scenario: String) { self.scenario = scenario }
    func calls() -> [Call] { values }
    func readRolePolicyBaseline(roomID: RoomID, actorUserID: UserID) throws -> GroupRolePolicyBaseline {
        values.append(.init(room: roomID, actor: actorUserID))
        switch scenario {
        case "forbidden": throw GroupRolePolicyBaselineError.actorNotMember
        case "notFound": throw GroupRolePolicyBaselineError.roomNotFound
        case "ownerChanged": throw RoomShardRouteError.routeConflict
        case "unavailable": throw GroupRolePolicyBaselineError.corruptPersistenceState
        default: break
        }
        return try .init(roomID: scenario == "wrongRoom" ? .init("00000000-0000-0000-0000-000000ABCDEF") : roomID, permissionRevision: 4, membershipRevision: 0, roomSequence: 9, adminPermissions: [.inviteMembers], memberPermissions: [])
    }
}

private actor GatewayOwnerChangedReadReceiptStore: ReadReceiptStore {
    private var received: [String] = []
    func record(command: RecordReadReceiptCommand, now: Date) throws -> ReadReceiptOutcome { received.append("record"); throw ReadReceiptStoreError.ownerChanged }
    func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID, cursor: String?, pageSize: Int) throws -> ReadReceiptReadersPage { received.append("readers"); throw ReadReceiptStoreError.ownerChanged }
    func setPreferences(command: SetReadReceiptPreferencesCommand, now: Date) throws -> SetReadReceiptPreferencesOutcome { throw ReadReceiptStoreError.ownerChanged }
    func calls() -> [String] { received }
}

// Returns domain outputs directly so response encoding is exercised independently of storage validation.
private actor GatewayResponseClockStore: ReadReceiptStore, LiveActivityStore, MessageEditStore, MessageWithdrawalStore,
    ConversationCapabilitiesStore, GroupCapabilitiesStore {
    func presenceBatch(_ requests: [PresenceObservationRequest], now: Date) async throws -> [PresenceObservationRequest: PresenceObservationOutcome] {
        try await fixturePresenceBatch(store: self, requests, now: now)
    }

    private var date: Date
    private var replay: Bool
    private let muteExpiryOnly: Bool
    private(set) var calls = 0
    init(date: Date, replay: Bool, muteExpiryOnly: Bool) { self.date = date; self.replay = replay; self.muteExpiryOnly = muteExpiryOnly }
    func recover(at date: Date) { self.date = date; replay = true }
    func setConversationState(actorUserID:UserID,command:ConversationStateCommand,now:Date) throws -> PersonalPreferenceReceipt {
        calls += 1
        let value=ConversationState(roomID:command.roomID,isPinned:command.isPinned,isArchived:command.isArchived,muteUntil:muteExpiryOnly ? date:nil,updatedAt:muteExpiryOnly ? now:date,revision:.init(rawValue:1)!)
        return try .init(identity:command.identity(actorUserID:actorUserID),fingerprint:command.fingerprint(actorUserID:actorUserID),outcome:.committed(.conversationState(value)),resolvedAtMilliseconds:1)
    }
    func recover(actorUserID:UserID,request:PersonalPreferenceRecoveryRequest,now:Date) -> PersonalPreferenceRecoveryResult { .unresolved }
    func setPinnedMessage(actorUserID: UserID, command: PinnedMessageCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) throws -> GroupCapabilitiesOutcome<PinnedMessage> {
        calls += 1
        let value = try PinnedMessage(roomID: command.roomID, messageID: command.messageID, isPinned: command.isPinned, roomSequence: 3, updatedAt: date)
        return replay ? .idempotent(value) : .applied(value)
    }
    func setAnnouncement(actorUserID: UserID, command: GroupAnnouncementCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) throws -> GroupCapabilitiesOutcome<GroupAnnouncement> {
        calls += 1
        let value = try GroupAnnouncement(roomID: command.roomID, body: command.body, revision: 2, roomSequence: 3, updatedAt: date)
        return replay ? .idempotent(value) : .applied(value)
    }
    func setRolePermissions(actorUserID: UserID, command: GroupRolePermissionsCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) throws -> GroupCapabilitiesOutcome<GroupRolePermissionsChange> { throw CancellationError() }
    func changeMemberRole(actorUserID: UserID, command: GroupMemberRoleCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) throws -> GroupCapabilitiesOutcome<GroupMemberRoleChange> { throw CancellationError() }

    func edit(command: EditMessageCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) throws -> MessageEditOutcome {
        calls += 1
        let value = try MessageEdit(roomID: command.roomID, messageID: command.messageID, text: command.text,
            messageRevision: 2, roomSequence: 3, eventID: eventID, createdAt: date)
        return replay ? .idempotent(value) : .edited(value)
    }
    func withdraw(command: WithdrawMessageCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) throws -> MessageWithdrawalOutcome {
        calls += 1
        let value = try MessageWithdrawal(roomID: command.roomID, messageID: command.messageID,
            messageRevision: 2, roomSequence: 3, eventID: eventID, createdAt: date)
        return replay ? .idempotent(value) : .withdrawn(value)
    }
    func change(command: ChangeRoomMembershipCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) throws -> RoomMembershipChangeOutcome {
        calls += 1
        let value = try RoomMembershipChange(roomID: command.roomID, targetUserID: command.targetUserID, action: command.action,
            membershipRevision: 2, roomSequence: 3, eventID: eventID, createdAt: date)
        return replay ? .idempotent(value) : .changed(value)
    }
    func apply(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) throws -> ModerationOutcome {
        calls += 1
        let value = try ModerationResult(roomID: command.roomID, operationID: command.operationID, action: command.action,
            targetUserID: command.targetUserID, messageID: command.messageID, messageRevision: command.action == .redactMessage ? 2 : nil,
            membershipRevision: command.action == .removeMember ? 2 : nil, muteUntil: muteExpiryOnly ? date : command.muteUntil,
            roomSequence: 3, eventID: eventID, createdAt: muteExpiryOnly ? now : date)
        return replay ? .idempotent(value) : .applied(value)
    }


    func record(command: RecordReadReceiptCommand, now: Date) throws -> ReadReceiptOutcome {
        calls += 1
        let value = try ReadReceipt(roomID: command.roomID, userID: command.actorUserID, readThroughRoomSequence: command.readThroughRoomSequence, recordedAt: date)
        return replay ? .idempotent(value) : .recorded(value)
    }
    func setPreferences(command: SetReadReceiptPreferencesCommand, now: Date) -> SetReadReceiptPreferencesOutcome {
        calls += 1
        let value = ReadReceiptPreferences(allowsDirectReadReceipts: command.allowsDirectReadReceipts, allowsGroupReadReceipts: command.allowsGroupReadReceipts, updatedAt: date)
        return replay ? .idempotent(value) : .updated(value)
    }
    func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID, cursor: String?, pageSize: Int) throws -> ReadReceiptReadersPage { throw CancellationError() }



    func setPreferences(command: SetLiveActivityPreferencesCommand, now: Date) -> SetLiveActivityPreferencesOutcome {
        calls += 1
        let value = LiveActivityPreferences(allowsOnlinePresence: command.allowsOnlinePresence, allowsTypingIndicators: command.allowsTypingIndicators, updatedAt: date)
        return replay ? .idempotent(value) : .updated(value)
    }
    func preferences(userID: UserID, now: Date) -> LiveActivityPreferences {
        calls += 1
        return .init(allowsOnlinePresence: true, allowsTypingIndicators: true, updatedAt: date)
    }
    func presence(roomID: RoomID, viewerUserID: UserID, now: Date) -> PresenceState {
        calls += 1
        return .init(roomID: roomID, targetUserID: .init(uuid: UUID()), isOnline: true, expiresAt: date)
    }
    func authorizeTyping(roomID: RoomID, actorUserID: UserID, now: Date) throws { throw CancellationError() }
    func authorizeObservation(roomID: RoomID, viewerUserID: UserID, subjectUserID: UserID, now: Date) throws { throw CancellationError() }
    func allowsOnlinePresence(userID: UserID) throws -> Bool { throw CancellationError() }
}

private actor GatewayReadReceiptSequenceStore: ReadReceiptStore {
    private(set) var calls = 0
    private var receipt: ReadReceipt?
    func record(command: RecordReadReceiptCommand, now: Date) throws -> ReadReceiptOutcome {
        calls += 1
        // Model the PostgreSQL adapter's existing signed binding boundary.
        guard Int64(exactly: command.readThroughRoomSequence) != nil else { throw ReadReceiptStoreError.corruptPersistenceState }
        if let receipt { return .idempotent(receipt) }
        let value = try ReadReceipt(roomID: command.roomID, userID: command.actorUserID,
            readThroughRoomSequence: command.readThroughRoomSequence, recordedAt: now)
        receipt = value
        return .recorded(value)
    }
    func setPreferences(command: SetReadReceiptPreferencesCommand, now: Date) throws -> SetReadReceiptPreferencesOutcome { throw CancellationError() }
    func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID, cursor: String?, pageSize: Int) throws -> ReadReceiptReadersPage { throw CancellationError() }
}

private struct GatewayMovedMembershipDirectory: RoomMembershipDirectoryStore {
    func list(_ request: RoomMembershipDirectoryRequest) async throws -> RoomMembershipDirectoryPage {
        throw RoomMembershipDirectoryError.ownerChanged
    }
}

private actor GatewayFailingGroupEventLogStore: GroupEventLogStore {
    let failure: RoomCallFailure
    private(set) var calls = 0
    init(failure: RoomCallFailure) { self.failure = failure }
    func pull(roomID: RoomID, actorUserID: UserID, afterRoomSequence: UInt64,
              pageSize: Int) throws -> GroupEventLogPage {
        calls += 1
        throw failure
    }
    func subscribe(roomID: RoomID, actorUserID: UserID) throws -> GroupEventSubscription {
        throw failure
    }
}
