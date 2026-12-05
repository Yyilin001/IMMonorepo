import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
@testable import IMClientRuntime
import IMClientKit
import XCTest

private struct RecoveryE2ECredentials: ClientMediaEdgeCredentialProvider {
    let account: LocalE2EAccountCredentials
    func mediaEdgeCredentials() async throws -> ClientMediaEdgeCredentials {
        .init(accessToken: account.accessToken, deviceID: account.deviceID)
    }
}
extension LocalE2EAccountCredentials {
    private func recoveryTransport(_ scheduler: AccountWorkScheduler) -> URLSessionMediaEdgeHTTPTransport {
        .init(executor: .init(scheduler: scheduler))
    }
    /// Reuses the caller's authenticated TCP connection when supplied. A
    /// standalone test call owns its socket through actual submit/recovery drain.
    func withMessageSendClient<Value: Sendable>(auth: AuthSession? = nil, connection existing: TLSFrameConnection? = nil, transport existingTransport: ProtobufSyncTransport? = nil,
        operation: (ProtobufMessageSendOperationClient) async throws -> Value) async throws -> Value {
        guard existing == nil || existingTransport != nil else { throw MessageSendTransportError.invalidResponse }
        let connection = try existing ?? TLSFrameConnection(endpoint: RealtimeEndpoint(host: "localhost", port: 7_443),
            frameLimits: FrameLimits(maximumPayloadBytes: 65_536, acceptedVersions: [0, UInt8(IMProtocolVersion.current)]))
        do {
            if await connection.messageSendSession() == nil {
                if let auth {
                    let credentials = try await auth.realtimeCredentials()
                    guard credentials.userID == userID, credentials.deviceID == deviceID else { throw MessageSendTransportError.authenticationRequired }
                    _ = try await connection.connectAndAuthenticate(accessToken: credentials.accessToken, deviceID: credentials.deviceID,
                        supportedCapabilityProfiles: ["base"])
                    try await auth.requireAuthenticatedEpoch(XCTUnwrap(credentials.sessionEpoch))
                } else {
                    _ = try await connection.connectAndAuthenticate(accessToken: accessToken, deviceID: deviceID,
                        supportedCapabilityProfiles: ["base"])
                }
            }
            let readiness = await connection.messageSendSession()
            let session = try XCTUnwrap(readiness)
            guard session.accountID == userID, session.deviceID == deviceID else { throw MessageSendTransportError.authenticationRequired }
            let transport = existingTransport ?? ProtobufSyncTransport(wire: connection, protocolVersion: session.protocolVersion)
            let value = try await operation(.init(transport: transport, connection: connection))
            if existing == nil { await connection.disconnect() }
            return value
        } catch {
            if existing == nil { await connection.disconnect() }
            throw error
        }
    }
    func sendMessage(roomID: RoomID, clientMessageID: ClientMessageID, text: String,
                     media: [MediaReference] = [], mentions: [MentionTarget] = [], auth: AuthSession? = nil, connection: TLSFrameConnection? = nil, transport: ProtobufSyncTransport? = nil) async throws -> MessageOperationAcceptance {
        guard media.isEmpty else { throw OperationWorkError.dependencyUnavailable }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBLocalSyncStore(databaseURL: root.appendingPathComponent("send.sqlite"),
            installationBinding: .init(value: UUID()), userID: userID)
        let scheduler = AccountWorkScheduler()
        do {
            return try await withMessageSendClient(auth: auth, connection: connection, transport: transport) { client in
            let service = MessageSendOperationService(accountID: userID, store: store, client: client)
            let intent = try SendIntent(id: UUID(), roomID: roomID, clientMessageID: clientMessageID,
                text: text, mentions: mentions, attachmentJobIDs: [])
            try await store.freezeSendIntent(intent)
            _ = try await store.handOffSendIntent(intent.id)
            let workID = try await store.databasePool.read { db in
                try XCTUnwrap(String.fetchOne(db, sql: "SELECT work_id FROM send_intents WHERE intent_id=?",
                    arguments: [intent.id.uuidString]).flatMap(UUID.init(uuidString:)))
            }
            let command = try await store.messageSendCommand(workID: workID)
            let limit = ContinuousClock.now + .seconds(60)
            while true {
                try Task.checkCancellation()
                let storedWork = try await store.operationWork(id: workID)
                let work = try XCTUnwrap(storedWork)
                if work.scheduling == .finished {
                    guard work.execution == .committed else {
                        print("IM_MESSAGE_SEND_TERMINAL execution=\(work.execution.rawValue) code=\(work.lastErrorCode ?? "none")")
                        throw OperationWorkError.invalidTransition
                    }
                    let original = try await client.recover(.init(identity: command.identity, fingerprint: command.fingerprint,
                        domainFingerprint: command.command.fingerprint))
                    let persisted = try await store.databasePool.read { db in
                        try XCTUnwrap(Data.fetchOne(db, sql: "SELECT terminal_receipt FROM operation_work WHERE work_id=?",
                            arguments: [workID.uuidString]))
                    }
                    let persistedProof = try JSONDecoder().decode(MessageSendOperationReceipt.self, from: persisted)
                    guard case .receipt(let proof) = original, proof == persistedProof,
                        proof.validates(identity: try command.identity, fingerprint: try command.fingerprint),
                        case .accepted(let accepted) = proof.outcome else { throw OperationWorkError.identityConflict }
                    await scheduler.closeAndDrain(); try await store.close()
                    return accepted
                }
                guard work.scheduling != .needsAttention, ContinuousClock.now < limit else { throw OperationWorkError.invalidTransition }
                if work.nextActionAt <= Date() {
                    if case .claimed(let claim) = try await store.claimOperationWork(id: workID, ownerID: UUID(), action: work.nextAction, now: Date()) {
                        try await service.execute(claim)
                    } else { try await Task.sleep(for: .milliseconds(50)) }
                } else { try await Task.sleep(for: .milliseconds(50)) }
            }
            }
        } catch {
            await scheduler.closeAndDrain(); try? await store.close(); throw error
        }
    }
    func createGroup(operationID: GroupRoomOperationID, title: String, members: [UserID]) async throws -> RoomID {
        let scheduler = AccountWorkScheduler()
        let client = try HTTPGroupCreationOperationClient(baseURL: XCTUnwrap(URL(string: "https://localhost:8443")),
            credentials: RecoveryE2ECredentials(account: self), transport: recoveryTransport(scheduler))
        do {
            let audience = try GroupCreationAudience.canonical(members, actorUserID: userID)
            let intent = try GroupCreationIntent(identity: .init(accountID: userID, scope: .account(userID), operation: .groupRoom(operationID)),
                title: title, capacityClass: .standard, initialMemberCount: audience.count,
                audienceDigest: GroupCreationAudience.digest(audience),
                firstSubmissionDeadlineMilliseconds: UInt64(Date().timeIntervalSince1970 * 1000) + 600_000)
            guard case .progress = try await client.begin(intent) else { throw OperationWorkError.invalidTransition }
            if !audience.isEmpty {
                guard case .progress = try await client.append(.init(intent: intent, offset: 0, memberUserIDs: audience)) else { throw OperationWorkError.invalidTransition }
            }
            let limit = ContinuousClock.now + .seconds(60)
            var result = try await client.finalize(intent)
            while true {
                try Task.checkCancellation()
                if case .receipt(let proof) = result {
                    guard proof.validates(intent: intent), case .created(let room, _, _, _) = proof.outcome,
                        try await client.recover(intent, action: .query) == .receipt(proof) else { throw OperationWorkError.identityConflict }
                    await scheduler.closeAndDrain(); return room
                }
                guard ContinuousClock.now < limit else { throw OperationWorkError.invalidTransition }
                try await Task.sleep(for: .milliseconds(100))
                result = try await client.recover(intent, action: .query)
            }
        } catch { await scheduler.closeAndDrain(); throw error }
    }
    func changeMembership(roomID: RoomID, operationID: MembershipOperationID, targetUserID: UserID,
                          action: RoomMembershipAction, expectedMembershipRevision: UInt64) async throws -> MembershipApplied {
        let scheduler = AccountWorkScheduler()
        let client = try HTTPMembershipOperationClient(baseURL: XCTUnwrap(URL(string: "https://localhost:8443")),
            credentials: RecoveryE2ECredentials(account: self), transport: recoveryTransport(scheduler))
        do {
            let intent = try MembershipIntent(roomID: roomID, actorUserID: userID, operationID: operationID,
                targetUserID: targetUserID, action: action, expectedMembershipRevision: expectedMembershipRevision,
                confirmedUntilMilliseconds: UInt64(Date().timeIntervalSince1970 * 1000) + 120_000)
            guard case .admitted(let admission) = try await client.admit(intent) else { throw OperationWorkError.invalidTransition }
            let command = try MembershipOperationCommand(intent: intent, admission: admission)
            let result = try await client.submit(command)
            guard case .receipt(let proof) = result, proof.validates(command: command), case .changed(let applied) = proof.outcome,
                try await client.recover(command, action: .query) == result else { throw OperationWorkError.identityConflict }
            await scheduler.closeAndDrain(); return applied
        } catch { await scheduler.closeAndDrain(); throw error }
    }
}
