import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import IMCore
import Testing

@Suite("HTTP group invitation client")
struct HTTPGroupInvitationClientTests {
    @Test func recoveryOnlyIntentClosesBeforeConfirmationExpiry() async throws {
        let account = UserID(uuid: UUID()), room = RoomID(uuid: UUID()), activation = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("invitation.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: .init(value: UUID()), userID: account)
        let client = RecoveryOnlyInvitationClient()
        let service = InvitationOperationService(accountID: account, activationID: activation, store: store,
            client: client, secrets: UnusedInvitationSecrets())
        let confirmation = try await service.confirmation(roomID: room,
            action: .revoke(inviteID: .init(uuid: UUID()), expectedMembershipRevision: 1))
        let id = try await service.enqueue(confirmation)
        let workID = try await store.trackInvitationRecovery(id: id)
        guard case .claimed(let claim) = try await store.claimOperationWork(id: workID, ownerID: UUID(), action: .reconcile, now: Date()) else {
            throw OperationWorkError.invalidTransition
        }
        #expect(Date().timeIntervalSince1970 * 1_000 < Double(confirmation.intent.confirmedUntilMilliseconds))
        try await service.execute(claim)
        let actions = await client.actions
        #expect(actions == [.closeIfAbsent])
        #expect(try await store.operationWork(id: workID)?.execution == .closed)
        #expect(try await store.operationWork(id: workID)?.identity == confirmation.intent.identity)
        #expect(try await store.invitationPending(id: id).command == nil)
        try await store.close()
    }

    @Test("review pages expose metadata only and reject mismatched or unbounded results", arguments: ["valid", "legacy", "wrong-room", "duplicate", "oversize", "terminal", "same-cursor", "empty-cursor", "long-cursor", "invalid-user"])
    func reviewPageContract(_ scenario: String) async throws {
        let base = try #require(URL(string: "https://account.example"))
        let room = RoomID(uuid: UUID()), applicant = UserID(uuid: UUID()), request = GroupJoinRequestID(uuid: UUID())
        var item: [String: Any] = ["request_id": request.rawValue, "room_id": room.rawValue,
            "invite_id": UUID().uuidString, "applicant_user_id": applicant.rawValue,
            "state": "pending", "created_at_ms": 1750000000000]
        if scenario == "legacy" { item["applicant_user_id"] = nil; item["applicant"] = ["user_id": applicant.rawValue, "display_name": "Old unleased name"] }
        if scenario == "wrong-room" { item["room_id"] = UUID().uuidString }
        if scenario == "invalid-user" { item["applicant_user_id"] = "" }
        if scenario == "terminal" { item["state"] = "cancelled"; item["decided_at_ms"] = 1750000001000 }
        var items = [item]
        if scenario == "duplicate" { items.append(item) }
        if scenario == "oversize" { items += (0..<2).map { _ in var copy = item; copy["request_id"] = UUID().uuidString; return copy } }
        let next: String = switch scenario { case "same-cursor": "prior"; case "empty-cursor": ""; case "long-cursor": String(repeating: "x", count: 1_025); default: "next" }
        let body = try JSONSerialization.data(withJSONObject: ["items": items, "next_cursor": next])
        let transport = RecordingGroupInvitationTransport(responses: [try response(status: 200, endpoint: base, body: String(decoding: body, as: UTF8.self))])
        let client = try HTTPGroupInvitationClient(baseURL: base,
            credentials: GroupInvitationCredentials(accessToken: "edge-token", deviceID: .init(uuid: UUID())), transport: transport)
        if scenario == "valid" {
            let page = try await client.pendingRequests(roomID: room, cursor: "prior", pageSize: 2)
            #expect(page.requests.first?.presentationKey == .init(userID: applicant, context: .groupJoinReview(room)))
            #expect(page.requests.first?.requestID == request && page.nextCursor == "next")
        } else {
            await #expect(throws: ClientGroupInvitationError.invalidResponse) {
                _ = try await client.pendingRequests(roomID: room, cursor: "prior", pageSize: 2)
            }
        }
        for size in [0, 101] {
            await #expect(throws: ClientGroupInvitationError.invalidRequest) {
                _ = try await client.pendingRequests(roomID: room, cursor: nil, pageSize: size)
            }
        }
        #expect(await transport.requests().count == 1)
    }

    @Test("create freezes an observed membership baseline and preserves its original admission")
    func createContract() async throws {
        let base=try #require(URL(string:"https://account.example")),room=RoomID(uuid:UUID()),account=UserID(uuid:UUID())
        let identity=try OperationIdentity(accountID:account,scope:.room(room),operation:.groupInvite(.init(uuid:UUID())))
        let now=UInt64(Date().timeIntervalSince1970*1000)
        let intent=try GroupInvitationOperationIntent(identity:identity,action:.create(lifetimeSeconds:3600,maximumApprovedUses:20,expectedMembershipRevision:4),confirmedUntilMilliseconds:now+120000)
        let admission=try GroupInvitationAdmission(id:.init(uuid:UUID()),identity:identity,intentFingerprint:intent.fingerprint,membershipRevision:4,issuedAtMilliseconds:now,expiresAtMilliseconds:now+120000)
        let command=try GroupInvitationOperationCommand(intent:intent,admission:admission)
        let endpoint=base.appending(path:"api/rooms/\(room.rawValue)/invitation-operations/submit")
        let reply=GroupInvitationOperationRecoveryResult.unresolved
        let transport=RecordingGroupInvitationTransport(responses:[try response(status:200,endpoint:endpoint,body:String(decoding:JSONEncoder().encode(reply),as:UTF8.self))])
        let client=try HTTPInvitationOperationClient(baseURL:base,credentials:GroupInvitationCredentials(accessToken:"edge-token",deviceID:.init(uuid:UUID())),transport:transport)
        #expect(try await client.submit(.init(command:command)) == .unresolved)
        let request=try #require(await transport.requests().first)
        #expect(request.url==endpoint && request.httpMethod=="POST")
        #expect(request.value(forHTTPHeaderField:"Cache-Control")=="no-store")
        #expect(try JSONDecoder().decode(GroupInvitationSubmission.self,from:#require(request.httpBody)).command==command)
    }

    @Test("preview sends its bearer secret only in the request body and maps unavailable links")
    func previewUnavailable() async throws {
        let baseURL = try #require(URL(string: "https://account.example"))
        let endpoint = baseURL.appendingPathComponent("api/group-invites/preview")
        let transport = RecordingGroupInvitationTransport(responses: [try response(status: 404, endpoint: endpoint, body: "")])
        let client = try HTTPGroupInvitationClient(
            baseURL: baseURL,
            credentials: GroupInvitationCredentials(
                accessToken: "edge-token",
                deviceID: try .init("00000000-0000-0000-0000-000000000211")
            ),
            transport: transport
        )
        let secret = try GroupInviteSecret(String(repeating: "B", count: 43))

        await #expect(throws: ClientGroupInvitationError.unavailable) {
            _ = try await client.preview(secret: secret)
        }
        let request = try #require(await transport.requests().first)
        #expect(request.url?.absoluteString.contains(secret.rawValue) == false)
        let body = try #require(request.httpBody)
        #expect(String(decoding: body, as: UTF8.self).contains(secret.rawValue))
    }

    @Test("plain HTTP endpoints are rejected before any credential access")
    func rejectsPlainHTTP() throws {
        #expect(throws: ClientGroupInvitationError.invalidEndpoint) {
            _ = try HTTPGroupInvitationClient(
                baseURL: #require(URL(string: "http://account.example")),
                credentials: GroupInvitationCredentials(
                    accessToken: "edge-token",
                    deviceID: try .init("00000000-0000-0000-0000-000000000221")
                )
            )
        }
    }

    @Test("original cancellation proof binds request, identity and fingerprint",arguments:[false,true])
    func cancelContract(wrongIdentity:Bool) async throws {
        let base=try #require(URL(string:"https://account.example")),room=RoomID(uuid:UUID()),account=UserID(uuid:UUID()),requestID=GroupJoinRequestID(uuid:UUID())
        let identity=try OperationIdentity(accountID:account,scope:.room(room),operation:.groupJoinRequest(.init(uuid:UUID())))
        let now=UInt64(Date().timeIntervalSince1970*1000)
        let intent=try GroupInvitationOperationIntent(identity:identity,action:.cancel(requestID:requestID),confirmedUntilMilliseconds:now+120000)
        let original=try GroupInvitationOperationIntent(identity:wrongIdentity ? .init(accountID:account,scope:.room(room),operation:.groupJoinRequest(.init(uuid:UUID()))) : identity,action:.cancel(requestID:requestID),confirmedUntilMilliseconds:now+120000)
        let receipt=try GroupInvitationOperationReceipt(intent:original,outcome:.applied(.requestCancelled(requestID:requestID)),resolvedAtMilliseconds:now)
        let endpoint=base.appending(path:"api/rooms/\(room.rawValue)/invitation-operations/operations/recover")
        let transport=RecordingGroupInvitationTransport(responses:[try response(status:200,endpoint:endpoint,body:String(decoding:JSONEncoder().encode(GroupInvitationOperationRecoveryResult.receipt(receipt)),as:UTF8.self))])
        let client=try HTTPInvitationOperationClient(baseURL:base,credentials:GroupInvitationCredentials(accessToken:"edge-token",deviceID:.init(uuid:UUID())),transport:transport)
        if wrongIdentity {await #expect(throws:GroupInvitationOperationValidationError.invalidReceipt) {try await client.recover(intent,action:.query)}}
        else {#expect(try await client.recover(intent,action:.query) == .receipt(receipt))}
        let request=try #require(await transport.requests().first)
        #expect(try JSONDecoder().decode(GroupInvitationRecoveryRequest.self,from:#require(request.httpBody)).intent==intent)
    }

    @Test func sharedReadsKeepIndependentSubscribersAndNeverShareAcrossAccountsOrPages() async throws {
        let base = try #require(URL(string: "https://account.example"))
        let queries = QueryCoordinator<Data>()
        let transport = SuspendedInvitationTransport()
        let credentials = GroupInvitationCredentials(accessToken: "token", deviceID: .init(uuid: UUID()))
        let activation = UUID()
        let scope = QueryScope(accountID: "account-a", authorizationDomain: "management", activationID: activation, generation: 1)
        let client = try HTTPGroupInvitationClient(baseURL: base, credentials: credentials, transport: transport, queries: queries, queryScope: scope)
        let room = RoomID(uuid: UUID())
        let first = Task { try await client.activeInvites(roomID: room) }
        let second = Task { try await client.activeInvites(roomID: room) }
        while await queries.snapshot().subscribers < 2 { await Task.yield() }
        first.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        while await transport.count() < 1 { await Task.yield() }
        #expect(await transport.count() == 1)
        await transport.complete()
        #expect(try await second.value.isEmpty)
        let other = try HTTPGroupInvitationClient(baseURL: base, credentials: credentials, transport: transport, queries: queries,
            queryScope: .init(accountID: "account-b", authorizationDomain: "management", activationID: activation, generation: 1))
        let a = Task { try await client.pendingRequests(roomID: room, cursor: nil, pageSize: 10) }
        let b = Task { try await client.pendingRequests(roomID: room, cursor: "next", pageSize: 10) }
        let c = Task { try await other.pendingRequests(roomID: room, cursor: nil, pageSize: 10) }
        while await transport.count() < 4 { await Task.yield() }
        #expect(await queries.snapshot().flights == 3)
        await queries.beginClose()
        await transport.complete()
        for task in [a, b, c] {
            await #expect(throws: QueryCoordinator<Data>.QueryError.self) { _ = try await task.value }
        }
        await queries.closeAndDrain()
    }

    @Test func retryAfterHTTPDateAndTransportCertaintyArePreserved() async throws {
        let base = try #require(URL(string: "https://account.example"))
        let credentials = GroupInvitationCredentials(accessToken: "token", deviceID: .init(uuid: UUID()))
        let formatter = DateFormatter(); formatter.locale = .init(identifier: "en_US_POSIX"); formatter.timeZone = .init(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        let response = try #require(HTTPURLResponse(url: base, statusCode: 429, httpVersion: nil,
            headerFields: ["Retry-After": formatter.string(from: Date().addingTimeInterval(7200))]))
        let client = try HTTPGroupInvitationClient(baseURL: base, credentials: credentials,
            transport: RecordingGroupInvitationTransport(responses: [(Data(), response)]))
        do { _ = try await client.activeInvites(roomID: .init(uuid: UUID())); Issue.record("expected throttling") }
        catch ClientGroupInvitationError.rateLimited(let seconds) { #expect((seconds ?? 0) >= 7198) }
        let failure = HTTPFailure(kind: .deadlineExceeded, service: "accountAPI", certainty: .notStarted)
        let failed = try HTTPGroupInvitationClient(baseURL: base, credentials: credentials, transport: FailedInvitationTransport(failure: failure))
        await #expect(throws: failure) { _ = try await failed.activeInvites(roomID: .init(uuid: UUID())) }
    }

    private func response(status: Int, endpoint: URL, body: String) throws -> (Data, HTTPURLResponse) {
        var headers = ["Cache-Control": "no-store"]
        if status == 200 { headers["Content-Type"] = "application/json" }
        return (
            Data(body.utf8),
            try #require(HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil, headerFields: headers))
        )
    }
}

private struct GroupInvitationCredentials: ClientPushEndpointCredentialProvider,ClientMediaEdgeCredentialProvider {
    let accessToken: String
    let deviceID: DeviceID

    func mediaEdgeCredentials() -> ClientMediaEdgeCredentials {.init(accessToken:accessToken,deviceID:deviceID)}
    func pushEndpointCredentials() -> ClientPushEndpointCredentials {
        .init(accessToken: accessToken, deviceID: deviceID)
    }
}

private actor RecordingGroupInvitationTransport: ClientGroupInvitationHTTPTransport,ClientMediaEdgeHTTPTransport {
    private var responses: [(Data, HTTPURLResponse)]
    private var captured: [URLRequest] = []

    init(responses: [(Data, HTTPURLResponse)]) { self.responses = responses }

    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        captured.append(request)
        guard !responses.isEmpty else { throw ClientGroupInvitationError.networkFailure }
        return responses.removeFirst()
    }

    func requests() -> [URLRequest] { captured }
}

private struct FailedInvitationTransport: ClientGroupInvitationHTTPTransport {
    let failure: HTTPFailure
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw failure }
}
private actor SuspendedInvitationTransport: ClientGroupInvitationHTTPTransport {
    private var requests: [URLRequest] = []
    private var waiting: [CheckedContinuation<(Data, HTTPURLResponse), any Error>] = []
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }
    func count() -> Int { requests.count }
    func complete() {
        let response = HTTPURLResponse(url: URL(string: "https://account.example")!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        let current = waiting; waiting = []
        for continuation in current { continuation.resume(returning: (Data("{\"items\":[]}".utf8), response)) }
    }
}

private actor RecoveryOnlyInvitationClient: InvitationOperationClient {
    var actions: [OperationRecoveryRequest.Action] = []
    func baseline(roomID: RoomID) async throws -> GroupInvitationOperationBaseline { throw OperationWorkError.invalidTransition }
    func admit(_ request: GroupInvitationAdmissionRequest) async throws -> GroupInvitationAdmissionResult { throw OperationWorkError.invalidTransition }
    func submit(_ submission: GroupInvitationSubmission) async throws -> GroupInvitationOperationRecoveryResult { throw OperationWorkError.invalidTransition }
    func recover(_ intent: GroupInvitationOperationIntent, action: OperationRecoveryRequest.Action) async throws -> GroupInvitationOperationRecoveryResult {
        actions.append(action)
        return .receipt(try .init(intent: intent, outcome: .closed, resolvedAtMilliseconds: UInt64(Date().timeIntervalSince1970 * 1_000)))
    }
}
private struct UnusedInvitationSecrets: InvitationSecretStoring {
    func save(_ authorization: GroupInvitationSecretAuthorization, reference: UUID, accountID: UserID) throws { throw InvitationSecretStoreError.unavailable }
    func load(reference: UUID, accountID: UserID) throws -> GroupInvitationSecretAuthorization { throw InvitationSecretStoreError.unavailable }
    func remove(reference: UUID, accountID: UserID) throws { throw InvitationSecretStoreError.unavailable }
}
