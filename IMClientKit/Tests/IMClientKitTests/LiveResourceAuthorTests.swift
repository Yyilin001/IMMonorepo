#if os(macOS)
import CoreGraphics
import Crypto
import Foundation
import ImageIO
import IMCore
import Network
import Security
import SwiftProtobuf
import Testing
import UniformTypeIdentifiers
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

/// Run only through scripts/verify_live_resource_authors.py. Both services,
/// their Actor transport, database, bytes and CA belong to that invocation.
@Suite("Live resource and author delivery", .serialized, .timeLimit(.minutes(2)),
       .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_RESOURCE_GATEWAY_PORT"] != nil))
struct LiveResourceAuthorTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_NICKNAME_DIRECTORY"] == "1"))
    func largeNicknameDirectoryIndependentDeviceReads() async throws {
        let fixture = try LiveAccountFixture(); defer { fixture.close() }
        let viewer = try await fixture.register(), author = try await fixture.register().credentials
        let second = try await fixture.login(viewer.handle)
        try #require(second.userID == viewer.credentials.userID && second.deviceID != viewer.credentials.deviceID)
        var request = URLRequest(url: fixture.url("__fixture__/room"))
        request.httpMethod = "POST"
        request.setValue(try #require(ProcessInfo.processInfo.environment["IM_LIVE_RESOURCE_FIXTURE_TOKEN"]), forHTTPHeaderField: "X-Resource-Fixture")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["viewer": viewer.credentials.userID.rawValue,
            "author": author.userID.rawValue, "directoryCount": "257"])
        let (data, response) = try await fixture.http.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        struct DirectorySeed: Decodable { let roomID: String; let directoryIDs: [String] }
        let seed = try JSONDecoder().decode(DirectorySeed.self, from: data)
        let room = try RoomID(seed.roomID)
        let expected = Set(try seed.directoryIDs.map { try UserID($0) }).union([author.userID])
        try #require(expected.count == 258)
        var expectedNames = Dictionary(uniqueKeysWithValues: try seed.directoryIDs.enumerated().map {
            (try UserID($0.element), "directory\($0.offset)")
        })
        expectedNames[author.userID] = "Directory author"
        try await updateNickname(fixture, author: author, room: room, expectedRevision: nil, name: "Directory author")
        let http = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
        func readAll(_ credentials: AuthCredentials, blocked: Bool) async throws -> Set<UserID> {
            let client = try HTTPGroupNicknamePresentationClient(groupsEndpoint: fixture.url("api/profile-presentations/groups"),
                actorUserID: credentials.userID, credentials: ResourceLiveCredentials(value: credentials), transport: http)
            var cursor: UserID?, seen = Set<UserID>(), pageCount = 0
            repeat {
                try Task.checkCancellation()
                let page = try await readNicknames(client, room: room, after: cursor, limit: 32)
                pageCount += 1
                try #require(pageCount <= 10 && page.retryable.isEmpty)
                for id in page.userIDs {
                    try #require(seen.insert(id).inserted)
                    if blocked && id == author.userID {
                        #expect(page.unavailable.contains(id) && page.snapshot(for: id) == nil)
                    } else {
                        let snapshot = try #require(page.snapshot(for: id))
                        #expect(snapshot.presentation.lease.deviceID == credentials.deviceID)
                        #expect(snapshot.presentation.groupMember?.groupNickname == expectedNames[id] && snapshot.avatar == nil)
                    }
                }
                if let next = page.nextCursor {
                    try #require(next == page.userIDs.last && next != cursor)
                }
                cursor = page.nextCursor
            } while cursor != nil
            #expect(pageCount == 9 && seen == expected)
            return seen
        }
        let firstIDs = try await readAll(viewer.credentials, blocked: false)
        let secondIDs = try await readAll(second, blocked: false)
        #expect(firstIDs == secondIDs)
        try await resourceBlock(fixture, account: author, target: viewer.credentials.userID)
        #expect(try await readAll(second, blocked: true) == expected)
        print("Live nickname directory: 258 entries, 9 pages per scan, two independently issued devices; blocked author withheld without cursor loss.")
    }

    @Test("slowResourceUploadKeepsControlAndCursorProgress",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_RESOURCE_SLOW_UPLOAD"] == "1"))
    func slowResourceUploadKeepsControlAndCursorProgress() async throws {
        let fixture = try LiveAccountFixture(); defer { fixture.close() }
        let author = try await fixture.register().credentials, viewer = try await fixture.register().credentials
        let room = try await seedRoom(fixture, viewer: viewer.userID, author: author.userID)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = Data(repeating: 65, count: 256 * 1024), file = directory.appendingPathComponent("slow.txt")
        try bytes.write(to: file)
        // One account owner, with an independently bounded byte lane. All three
        // production leaf executors below share this exact scheduler instance.
        let scheduler = AccountWorkScheduler(configuration: .init(ordinaryLimit: 1, serviceLimit: 1, byteTransferLimit: 1))
        let http = URLSessionMediaEdgeHTTPTransport(executor: .init(session: fixture.http, scheduler: scheduler))
        let credentials = ResourceLiveCredentials(value: author)
        let uploads = try HTTPResourceUploadClient(endpoint: fixture.url("api/resource-uploads"), credentials: credentials, transport: http)
        let session = try await uploads.create(.init(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
            usage: .messageAttachment(room), contentType: "text/plain", byteCount: Int64(bytes.count),
            checksum: .init(value: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())))
        let plan = try #require(try await uploads.target(session))
        try #require(plan.mode == .httpPut)
        let connection = try connection(authorSupplements: false, scheduler: scheduler)
        let local = try GRDBLocalSyncStore(databaseURL: directory.appendingPathComponent("author.sqlite"),
            installationBinding: .init(value: UUID()), userID: author.userID)
        var uploadTask: Task<Void, Error>?
        do {
            let authenticated = try await authenticate(connection, author)
            let transport = ProtobufSyncTransport(wire: connection, protocolVersion: authenticated.protocolVersion)
            _ = try await transport.subscribeToGroupEvents(roomID: room, afterRoomSequence: 0)
            _ = try await slowUploadControl(fixture, action: "arm", method: "POST")
            let executor = URLSessionResourcePlanExecutor(session: fixture.http, scheduler: scheduler)
            let task = Task { try await executor.upload(fileURL: file, plan: plan) }
            uploadTask = task
            let deadline = ContinuousClock.now + .seconds(10)
            var state = try await slowUploadControl(fixture, action: "state", method: "GET")
            while !state.waiting && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                state = try await slowUploadControl(fixture, action: "state", method: "GET")
            }
            try #require(state.waiting && state.active == 1 && state.hits == 1 && state.bodyBytesRead >= 16 * 1024 && state.completed == 0 && state.expired == 0)
            // The held upload owns a permit; concurrent TLS maintenance may
            // legitimately own another permit in its independent lane.
            #expect(await scheduler.snapshot().active >= 1)
            let client = ProtobufMessageSendOperationClient(transport: transport, connection: connection)
            let command = try MessageSendOperationCommand(command: .init(roomID: room, senderUserID: author.userID,
                clientMessageID: .init(uuid: UUID()), text: "control progresses while bytes remain blocked", media: [], mentions: [],
                limits: .init(maxUTF8Bytes: 4096)), firstSubmissionDeadlineMilliseconds: UInt64(Date().timeIntervalSince1970 * 1000) + 86400000)
            guard case .receipt(let receipt) = try await client.submit(command),
                  try receipt.validates(identity: command.identity, fingerprint: command.fingerprint),
                  case .accepted(let accepted) = receipt.outcome else { throw ResourceLiveFailure.presentation }
            guard case .receipt(let recovered) = try await client.recover(.init(identity: command.identity,
                fingerprint: command.fingerprint, domainFingerprint: command.command.fingerprint)) else { throw ResourceLiveFailure.presentation }
            #expect(recovered == receipt)
            let hint = try await bounded { try await connection.nextGroupEventAvailabilityHint() }
            #expect(hint.roomID == room && hint.highWatermark == accepted.roomSequence)
            let page = try await transport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 20)
            _ = try await local.applyGroupEventPage(page)
            #expect(try await local.messages(in: room).contains { $0.messageID == accepted.messageID && $0.roomSequence == accepted.roomSequence })
            // HTTP receipt/query and this uploading account's own TCP pull all
            // completed before the held body can resume, not on a viewer lane.
            state = try await slowUploadControl(fixture, action: "state", method: "GET")
            try #require(state.waiting && state.active == 1 && state.completed == 0 && !state.released && state.expired == 0)
            _ = try await slowUploadControl(fixture, action: "release", method: "POST")
            try await task.value
            uploadTask = nil
            let completed = try await slowUploadControl(fixture, action: "state", method: "GET")
            #expect(completed.completed == 1 && completed.active == 0 && completed.expired == 0)
            _ = try await uploads.finalize(session)
            await connection.disconnect()
            await scheduler.closeAndDrain()
            #expect(await scheduler.snapshot().active == 0)
            try await local.close()
        } catch {
            _ = try? await slowUploadControl(fixture, action: "release", method: "POST")
            uploadTask?.cancel()
            if let uploadTask { _ = await uploadTask.result }
            await connection.disconnect()
            await scheduler.closeAndDrain()
            try? await local.close()
            throw error
        }
    }

    private func slowUploadControl(_ fixture: LiveAccountFixture, action: String, method: String) async throws -> SlowResourceUploadState {
        var request = URLRequest(url: fixture.url("__fixture__/slow-upload/" + action))
        request.httpMethod = method
        if method == "POST" { request.setValue("0", forHTTPHeaderField: "Content-Length") }
        request.setValue(try #require(ProcessInfo.processInfo.environment["IM_LIVE_RESOURCE_FIXTURE_TOKEN"]), forHTTPHeaderField: "X-Resource-Fixture")
        let (data, response) = try await fixture.http.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        return try JSONDecoder().decode(SlowResourceUploadState.self, from: data)
    }

    @Test("real resource upload, author delivery, byte access and block revocation")
    func resourceLifecycle() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let author = try await fixture.register().credentials
        let viewer = try await fixture.register().credentials
        let room = try await seedRoom(fixture, viewer: viewer.userID, author: author.userID)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.jpg")
        let previews = try liveAvatarPreviews()
        let bytes = previews.posterJPEG
        try bytes.write(to: source)
        let mediaID = MediaID(uuid: UUID())
        let mediaHTTP = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
        let upload = try HTTPResourceUploadClient(endpoint: fixture.url("api/resource-uploads"),
            credentials: ResourceLiveCredentials(value: author), transport: mediaHTTP)
        #expect(try await upload.capabilities().allowedUsages.contains(.userAvatar))
        let checksum = try ResourceChecksum(value: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        var session = try await upload.create(.init(operationID: .init(uuid: UUID()), mediaID: mediaID,
            usage: .userAvatar, contentType: "image/jpeg", byteCount: Int64(bytes.count), checksum: checksum,
            clientImageDimensions: previews.posterDimensions, clientPreviews: previews))
        let uploadDeadline = ContinuousClock.now + .seconds(120)
        while let plan = try await upload.target(session) {
            guard ContinuousClock.now < uploadDeadline else { throw ResourceLiveFailure.processing }
            try await URLSessionResourcePlanExecutor(session: fixture.http).upload(fileURL: source, plan: plan)
            if plan.mode == .httpPut { break }
            session = try await upload.status(session.locator)
        }
        session = try await upload.finalize(session)
        let processingDeadline = ContinuousClock.now + .seconds(20)
        while session.resourceState != .ready && ContinuousClock.now < processingDeadline {
            guard session.state != .failed, session.resourceState != .rejected else { throw ResourceLiveFailure.processing }
            try await Task.sleep(for: .milliseconds(200))
            session = try await upload.status(session.locator)
        }
        try #require(session.resourceState == .ready)
        let ownProfile = try HTTPOwnProfileClient(endpoint: fixture.url("api/profile/me"),
            credentials: ResourceLiveCredentials(value: author), transport: URLSessionPushEndpointHTTPTransport(session: fixture.http))
        let before = try await ownProfile.currentProfile()
        let result = try await ownProfile.patchProfile(.init(actorUserID: before.userID, operationID: .init(uuid: UUID()), expectedRevision: before.revision,
            patch: .init(displayName: .set("Resource author"), avatar: .set(.init(mediaID: mediaID))), firstSubmissionDeadlineMilliseconds: UInt64(Date().addingTimeInterval(120).timeIntervalSince1970 * 1000)))
        let updated = try #require(result.currentSnapshot)
        #expect(updated.avatar?.mediaID == mediaID)
        let authorHandle = try #require(updated.publicIdentity?.handle)
        let discovery = try HTTPPublicIdentityDirectory(endpoint: fixture.url("api/public-identities/resolve"),
            actorUserID: viewer.userID, credentials: ResourceLiveCredentials(value: viewer),
            transport: URLSessionPushEndpointHTTPTransport(session: fixture.http))
        let found = try await discovery.resolveForPresentation(handle: authorHandle.description)
        #expect(found.identity.userID == author.userID && found.identity.displayName == "Resource author")
        #expect(found.resolution.actorUserID == viewer.userID && found.resolution.deviceID == viewer.deviceID)
        #expect(found.isValid())
        try await updateNickname(fixture, author: author, room: room, expectedRevision: nil, name: "Room author")
        print("Live resource: uploaded, processed and bound an avatar through HTTPS.")

        let authorConnection = try connection(authorSupplements: false)
        let viewerConnection = try connection(authorSupplements: true)
        let local = try GRDBLocalSyncStore(databaseURL: directory.appendingPathComponent("viewer.sqlite"),
            installationBinding: .init(value: UUID()), userID: viewer.userID)
        let profiles = try HTTPProfilePresentationClient(endpoint: fixture.url("api/profile-presentations/batch"),
            credentials: ResourceLiveCredentials(value: viewer), transport: mediaHTTP)
        let repository = ProfilePresentationRepository(actorUserID: viewer.userID, deviceID: viewer.deviceID,
            reader: profiles, nicknameRevisions: { try await local.groupNicknameRevisions(keys: $0) })
        let activation = await repository.activateVisiblePage()
        do {
            let authorSession = try await authenticate(authorConnection, author)
            let viewerSession = try await authenticate(viewerConnection, viewer)
            let authorTransport = ProtobufSyncTransport(wire: authorConnection, protocolVersion: authorSession.protocolVersion)
            let viewerTransport = ProtobufSyncTransport(wire: viewerConnection, protocolVersion: viewerSession.protocolVersion)
            _ = try await resourceRelationship(fixture,account:author,target:viewer.userID,action:.request)
            _ = try await resourceRelationship(fixture,account:viewer,target:author.userID,action:.accept)
            let directRoom = try await resourceOpenDirect(fixture,account:author,target:viewer.userID)
            let directView = try await viewerConnection.beginAuthorPresentationView(roomID: directRoom.roomID)
            _ = try await viewerTransport.subscribeToGroupEvents(roomID: directRoom.roomID,
                afterRoomSequence: 0)
            try await viewerTransport.startAuthorPresentation(directView)
            let directSent = try await resourceSend(fixture, client: .init(transport: authorTransport, connection: authorConnection), account:author,roomID: directRoom.roomID,
                clientMessageID: .init(uuid: UUID()), text: "A direct author with an avatar", media: [], mentions: [])
            print("Live resource stage: awaiting direct availability hint.")
            let directHint = try await bounded {
                while true {
                    let value = try await viewerConnection.nextGroupEventAvailabilityHint()
                    if value.roomID == directRoom.roomID, value.highWatermark >= directSent.roomSequence { return value }
                }
            }
            print("Live resource stage: received direct availability hint.")
            #expect(directHint.roomID == directRoom.roomID && directHint.highWatermark == directSent.roomSequence)
            // No history pull or profile HTTP read occurs between this send and
            // receive: this presentation must come from committed direct delivery.
            print("Live resource stage: awaiting direct author presentation delta.")
            var directDelta = try await bounded { try await viewerConnection.nextAuthorPresentationDelta(for: directView) }
            print("Live resource stage: received direct author presentation delta.")
            // A permitted transient supplement is not a terminal presentation.
            // Honor its actual notBefore, then commit a distinct live message
            // on the same view. No history or HTTP profile pull may manufacture
            // the live-delivery proof, and the original send is never repeated.
            for attempt in 0..<4 {
                guard directDelta.entries.count == 1,
                      case .retryable(_, let notBefore) = directDelta.entries[0] else { break }
                guard notBefore <= ContinuousClock.now + .seconds(20) else { throw ResourceLiveFailure.processing }
                print("Live resource stage: direct supplement explicitly retryable; awaiting its notBefore.")
                try await ContinuousClock().sleep(until: notBefore)
                _ = try await resourceSend(fixture, client: .init(transport: authorTransport, connection: authorConnection),
                    account: author, roomID: directRoom.roomID, clientMessageID: .init(uuid: UUID()),
                    text: "A distinct live supplement attempt \(attempt + 1)", media: [], mentions: [])
                directDelta = try await bounded { try await viewerConnection.nextAuthorPresentationDelta(for: directView) }
            }
            try #require(directDelta.entries.count == 1)
            guard case .presentation(let directProfile, let directAvatar, let directDeadline, let directAvatarDeadline) = directDelta.entries[0] else {
                let reason: String
                switch directDelta.entries[0] {
                case .retryable: reason = "retryable-exhausted"
                case .unavailable: reason = "unavailable"
                case .presentation: reason = "presentation"
                }
                Issue.record("Direct live author supplement did not produce a presentation: \(reason)")
                throw ResourceLiveFailure.presentation
            }
            #expect(directDelta.view == directView)
            #expect(directProfile.lease.key == .init(userID: author.userID, context: .room(directRoom.roomID)))
            #expect(directProfile.lease.actorUserID == viewer.userID && directProfile.lease.deviceID == viewer.deviceID)
            #expect(directProfile.view.publicIdentity?.displayName == "Resource author")
            #expect(directProfile.groupMember == nil && directAvatar?.mediaID == mediaID)
            #expect(directDeadline > .now && directAvatarDeadline.map { $0 > .now } == true)
            await viewerConnection.endAuthorPresentationView(directView)
            try await viewerTransport.stopAuthorPresentation(directView)
            print("Live resource: direct-message TLS supplement authorized for its viewer, device and room without a profile pull.")
            let liveView = try await viewerConnection.beginAuthorPresentationView(roomID: room)
            _ = try await viewerTransport.subscribeToGroupEvents(roomID: room, afterRoomSequence: 1)
            try await viewerTransport.startAuthorPresentation(liveView)
            let sent = try await resourceSend(fixture, client: .init(transport: authorTransport, connection: authorConnection), account:author,roomID: room, clientMessageID: .init(uuid: UUID()),
                text: "An author with a new avatar", media: [], mentions: [])
            print("Live resource stage: awaiting group availability hint.")
            let hint = try await bounded {
                while true {
                    let value = try await viewerConnection.nextGroupEventAvailabilityHint()
                    if value.roomID == room, value.highWatermark >= sent.roomSequence { return value }
                }
            }
            print("Live resource stage: received group availability hint.")
            #expect(hint.roomID == room && hint.highWatermark == 2)
            print("Live resource stage: awaiting group author presentation delta.")
            let live = try await bounded { try await viewerConnection.nextAuthorPresentationDelta(for: liveView) }
            print("Live resource stage: received group author presentation delta.")
            try #require(live.entries.count == 1)
            guard case .presentation(let livePresentation, let liveAvatar, _, _) = live.entries[0] else {
                Issue.record("Live broadcast author did not produce an authorized presentation")
                throw ResourceLiveFailure.presentation
            }
            #expect(livePresentation.view.publicIdentity?.displayName == "Resource author" && liveAvatar?.mediaID == mediaID)
            #expect(livePresentation.groupMember?.groupNickname == "Room author" && livePresentation.groupMember?.revision.rawValue == 1)
            await viewerConnection.endAuthorPresentationView(liveView)
            try await viewerTransport.stopAuthorPresentation(liveView)
            // A new nonce starts after the only message was broadcast. Its
            // supplement can therefore originate only in the subsequent pull.
            let view = try await viewerConnection.beginAuthorPresentationView(roomID: room)
            _ = try await viewerTransport.subscribeToGroupEvents(roomID: room, afterRoomSequence: 2)
            try await viewerTransport.startAuthorPresentation(view)
            let page = try await viewerTransport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 20)
            #expect(page.events.count == 2)
            #expect(page.nextRoomSequence == 2)
            let nicknameEvent = try #require(page.events.first)
            #expect(nicknameEvent.projectionKind == "group_capability")
            let nicknamePayload = try IMRoomEventPayload(serializedBytes: nicknameEvent.payload)
            #expect(nicknamePayload.eventType == "group.nickname_changed")
            #expect(try UserID(wireBytes: nicknamePayload.groupNicknameChanged.targetUserID) == author.userID)
            #expect(nicknamePayload.unknownFields.data.isEmpty && nicknamePayload.groupNicknameChanged.unknownFields.data.isEmpty)
            _ = try await local.applyGroupEventPage(page)
            var received = try await bounded { try await viewerConnection.nextAuthorPresentationDelta(for: view) }
            // A raw history reader, like the app scheduler, must honor an
            // explicit retryable supplement instead of treating it as final.
            for _ in 0..<4 {
                guard received.entries.count == 1,
                      case .retryable(_, let notBefore) = received.entries[0] else { break }
                guard notBefore <= ContinuousClock.now + .seconds(20) else { throw ResourceLiveFailure.processing }
                try await ContinuousClock().sleep(until: notBefore)
                _ = try await viewerTransport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 20)
                received = try await bounded { try await viewerConnection.nextAuthorPresentationDelta(for: view) }
            }
            try #require(received.entries.count == 1)
            guard case .presentation(let value, let optionalAvatar, let presentationDeadline, let avatarDeadline) = received.entries[0],
                  let avatar = optionalAvatar else {
                let reason: String
                switch received.entries[0] {
                case .retryable: reason = "retryable"
                case .unavailable: reason = "unavailable"
                case .presentation: reason = "presentation-without-avatar"
                }
                Issue.record("History author did not produce an authorized avatar: \(reason)")
                throw ResourceLiveFailure.presentation
            }
            let key = ProfileViewLookupKey(userID: author.userID, context: .room(room))
            #expect(received.view == view)
            #expect(value.lease.key == key && value.lease.actorUserID == viewer.userID && value.lease.deviceID == viewer.deviceID)
            #expect(value.view.publicIdentity?.displayName == "Resource author")
            #expect(value.groupMember?.groupNickname == "Room author" && value.groupMember?.revision.rawValue == 1)
            #expect(avatar.mediaID == mediaID)
            #expect(presentationDeadline > .now && avatarDeadline.map { $0 > .now } == true)
            _ = try await repository.retainVisibleInterest(for: key, activation: activation)
            let binding = try await repository.bindAuthorView(view, activation: activation)
            try await repository.ingest(received, binding: binding)
            #expect(await repository.cachedPresentation(for: key, activation: activation)?.groupMember?.revision.rawValue == 1)
            let plan = try #require(avatar.plan)
            let target = try ClientMediaTransferTarget(downloadPlan: plan)
            let backgroundGrant = try #require(target.backgroundDownloadAuthorization)
            #expect(backgroundGrant.checksum == target.checksum && backgroundGrant.expectedByteCount == target.expectedByteCount)
            #expect(try BackgroundDownloadRequest.make(target: target).httpMethod == "GET")
            let transfer = URLSessionMediaByteTransfer(session: fixture.http)
            let downloaded = directory.appendingPathComponent("avatar.jpg")
            try await transfer.download(target: target, destinationURL: downloaded)
            try checkAvatar(at: downloaded)
            // A second byte request uses the same immutable bytes. Capability
            // checking must still run before an already populated shared cache.
            try await transfer.download(target: target, destinationURL: directory.appendingPathComponent("warm.jpg"))
            var invalid = try #require(URLComponents(url: plan.url, resolvingAgainstBaseURL: false))
            invalid.queryItems = [.init(name: "cap", value: "invalid-capability")]
            let (_, response) = try await fixture.http.data(from: try #require(invalid.url))
            #expect((response as? HTTPURLResponse)?.statusCode == 404)
            print("Live resource: distinct broadcast and history TLS supplements; verified 128px bytes; invalid capability rejected on warm cache.")

            // This HTTP fallback crosses from Account to the separately running
            // Gateway Actor host, then checks real control and room SQL again.
            let visible = try await readReviewPage(profiles, keys: [key])
            #expect(visible.presentations[key]?.view.publicIdentity?.displayName == "Resource author")
            #expect(visible.avatars[key]?.mediaID == mediaID)
            // Directory membership and receipt disclosure do not distribute
            // bare profile text. Resolve the same IDs separately under leases.
            let roster = try await viewerTransport.listRoomMembers(roomID: room, cursor: nil, pageSize: 100)
            #expect(Set(roster.members.map(\.userID)) == [author.userID, viewer.userID])
            var rosterRequest = IMEnvelope(); rosterRequest.listRoomMembers = .init()
            rosterRequest.listRoomMembers.roomID = try room.requireWireBytes(); rosterRequest.listRoomMembers.pageSize = 100
            let rawRoster = try await viewerTransport.requestEnvelope(rosterRequest)
            try #require(rawRoster.roomMembersPage.members.count == 2)
            for member in rawRoster.roomMembersPage.members {
                let fields = try #require(JSONSerialization.jsonObject(with: member.jsonUTF8Data()) as? [String: Any])
                #expect(Set(fields.keys) == ["userId", "role"])
                #expect(member.unknownFields.data.isEmpty)
            }
            _ = try await viewerTransport.recordReadReceipt(roomID: room, operationID: .init(uuid: UUID()), readThroughRoomSequence: sent.roomSequence)
            let readers = try await authorTransport.listReadReceiptReaders(roomID: room, messageID: sent.messageID, cursor: nil, pageSize: 50)
            #expect(readers.readers.map(\.userID) == [viewer.userID])
            var receiptRequest = IMEnvelope(); receiptRequest.listReadReceiptReaders = .init()
            receiptRequest.listReadReceiptReaders.roomID = try room.requireWireBytes()
            receiptRequest.listReadReceiptReaders.messageID = try sent.messageID.requireWireBytes()
            receiptRequest.listReadReceiptReaders.pageSize = 50
            let rawReaders = try await authorTransport.requestEnvelope(receiptRequest)
            let rawReader = try #require(rawReaders.readReceiptReadersPage.readers.first)
            let readerFields = try #require(JSONSerialization.jsonObject(with: rawReader.jsonUTF8Data()) as? [String: Any])
            #expect(Set(readerFields.keys) == ["userId"] && rawReader.unknownFields.data.isEmpty)
            let preferences = try HTTPAccountPreferenceOperationClient(baseURL: fixture.url(""),
                credentials: ResourceLiveCredentials(value: viewer), transport: mediaHTTP)
            let preferenceBaseline = try await preferences.baseline(kind: .readReceiptPreference)
            let preferenceCommand = try AccountPreferenceCommand(identity: .init(accountID: viewer.userID, scope: .account(viewer.userID),
                operation: .readReceiptPreference(.init(uuid: UUID()))), value: .readReceipt(allowsDirectReadReceipts: true, allowsGroupReadReceipts: false),
                expectedRevision: preferenceBaseline.revision, firstSubmissionDeadlineMilliseconds: UInt64(Date().timeIntervalSince1970 * 1_000) + 120_000)
            guard case .receipt(let preferenceProof) = try await preferences.submit(preferenceCommand), preferenceProof.validates(command: preferenceCommand) else { Issue.record("Expected original preference proof"); return }
            #expect(try await authorTransport.listReadReceiptReaders(roomID: room, messageID: sent.messageID, cursor: nil, pageSize: 50).readers.isEmpty)
            print("Live resource: TLS roster and reader pages contain IDs only; changing disclosure preferences still hides the reader.")
            #expect(visible.presentations[key]?.groupMember?.groupNickname == "Room author")
            let nicknamePages = try HTTPGroupNicknamePresentationClient(
                groupsEndpoint: fixture.url("api/profile-presentations/groups"), actorUserID: viewer.userID,
                credentials: ResourceLiveCredentials(value: viewer), transport: mediaHTTP)
            let names = try await readNicknames(nicknamePages, room: room)
            #expect(names.userIDs == [author.userID] && names.nextCursor == nil)
            #expect(names.snapshot(for: author.userID)?.presentation.groupMember?.groupNickname == "Room author")
            #expect(names.snapshot(for: author.userID)?.avatar == nil)
            let endOfNames = try await readNicknames(nicknamePages, room: room, after: author.userID)
            #expect(endOfNames.userIDs.isEmpty && endOfNames.nextCursor == nil)
            // The public profile and membership revisions remain unchanged.
            // Compression must still deliver the independent nickname version.
            try await updateNickname(fixture, author: author, room: room, expectedRevision: 1, name: "Renamed author")
            let renamedPage = try await viewerTransport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 20)
            _ = try await local.applyGroupEventPage(renamedPage)
            #expect(try await local.groupNicknameRevisions(keys: [key])[key] == 2)
            try await repository.refreshNicknameInvalidations()
            #expect(await repository.cachedSnapshot(for: key, activation: activation) == nil)
            let renamed = try await bounded { try await viewerConnection.nextAuthorPresentationDelta(for: view) }
            guard case .presentation(let renamedValue, _, _, _) = renamed.entries.first else { throw ResourceLiveFailure.presentation }
            #expect(renamedValue.groupMember?.groupNickname == "Renamed author" && renamedValue.groupMember?.revision.rawValue == 2)
            #expect(renamedValue.view.revision == value.view.revision && renamedValue.lease.contextRevision == value.lease.contextRevision)
            try await repository.ingest(renamed, binding: binding)
            #expect(await repository.cachedPresentation(for: key, activation: activation)?.groupMember == renamedValue.groupMember)
            try await updateNickname(fixture, author: author, room: room, expectedRevision: 2, name: nil)
            let clearedPage = try await viewerTransport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 20)
            _ = try await local.applyGroupEventPage(clearedPage)
            // Reads also check the durable floor if its notification has not run.
            #expect(await repository.cachedSnapshot(for: key, activation: activation) == nil)
            let cleared = try await bounded { try await viewerConnection.nextAuthorPresentationDelta(for: view) }
            guard case .presentation(let clearedValue, _, _, _) = cleared.entries.first else { throw ResourceLiveFailure.presentation }
            #expect(clearedValue.groupMember?.groupNickname == nil && clearedValue.groupMember?.revision.rawValue == 3)
            try await repository.ingest(cleared, binding: binding)
            #expect(await repository.cachedPresentation(for: key, activation: activation)?.groupMember == clearedValue.groupMember)
            try await updateNickname(fixture, author: author, room: room, expectedRevision: 3, name: "Private group name")
            try await resourceBlock(fixture, account: author, target: viewer.userID)
            let blockedPage = try await viewerTransport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 20)
            _ = try await local.applyGroupEventPage(blockedPage)
            #expect(try await local.groupNicknameRevisions(keys: [key])[key] == 4)
            #expect(await repository.cachedSnapshot(for: key, activation: activation) == nil)
            let revoked = try await bounded { try await viewerConnection.nextAuthorPresentationDelta(for: view) }
            try #require(revoked.entries.count == 1)
            guard case .unavailable(let unavailable, _) = revoked.entries[0] else { throw ResourceLiveFailure.revocation }
            #expect(unavailable.key == key)
            try await repository.ingest(revoked, binding: binding)
            #expect(await repository.cachedSnapshot(for: key, activation: activation) == nil)
            let hidden = try await readReviewPage(profiles, keys: [key])
            #expect(hidden.unavailable.contains(key) && hidden.presentations.isEmpty && hidden.avatars.isEmpty)
            await #expect(throws: PublicIdentityDirectoryClientError.notFound) {
                try await discovery.resolveForPresentation(handle: authorHandle.description)
            }
            let hiddenNames = try await readNicknames(nicknamePages, room: room)
            #expect(hiddenNames.unavailable == [author.userID] && hiddenNames.snapshot(for: author.userID) == nil)
            var nameRequest = URLRequest(url: fixture.url("api/profile-presentations/groups/\(room.rawValue)/nicknames"))
            nameRequest.setValue("Bearer " + viewer.accessToken, forHTTPHeaderField: "Authorization")
            nameRequest.setValue(viewer.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
            var (nameBody, nameResponse) = try await fixture.http.data(for: nameRequest)
            // This raw response assertion bypasses the presentation repository's
            // cooldown. Honor the real admission limit with at most two retries.
            for _ in 0..<2 {
                guard let response = nameResponse as? HTTPURLResponse, response.statusCode == 429 else { break }
                let delay = try #require(response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
                try #require(delay.isFinite && delay >= 0 && delay <= 5)
                try await Task.sleep(for: .seconds(delay + 0.05))
                (nameBody, nameResponse) = try await fixture.http.data(for: nameRequest)
            }
            #expect((nameResponse as? HTTPURLResponse)?.statusCode == 200)
            #expect((nameResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
            #expect(!String(decoding: nameBody, as: UTF8.self).contains("Private group name"))
            // Previously issued capabilities retain their explicitly bounded
            // TTL. The block test asserts that no NEW access is issued.
            await viewerConnection.endAuthorPresentationView(view)
            try await viewerTransport.stopAuthorPresentation(view)
            let recipient = try await fixture.register().credentials
            let resourceRoom = try await seedRoom(fixture, viewer: recipient.userID, author: author.userID)
            let recipientConnection = try connection(authorSupplements: false)
            do {
                let recipientSession = try await authenticate(recipientConnection, recipient)
                let recipientTransport = ProtobufSyncTransport(wire: recipientConnection, protocolVersion: recipientSession.protocolVersion)
                for sample in [RoomResourceSample.text, .audio, .video] {
                    try await verifyMessageDownload(fixture, author: author, recipient: recipient, room: resourceRoom,
                        transport: authorTransport, connection: authorConnection, recipientTransport: recipientTransport,
                        directory: directory, sample: sample)
                }
                await recipientConnection.disconnect()
            } catch { await recipientConnection.disconnect(); throw error }
            print("Live resource: Actor HTTP fallback and later TLS supplement both reject the newly blocked viewer.")
            print("Live resource: nickname room events persisted through revision 4; same-view authorized updates restored only current content.")
            print("Live resource: nickname directory pages carry leases, do not pre-sign avatars, and withhold blocked nickname text.")
            print("Live resource: exact discovery binds viewer/device/handle and a short deadline; a later lookup hides the blocked account.")
            try await verifyJoinReview(fixture, manager: author, ordinary: viewer, room: room)
            await repository.close()
            try await local.close()
            await viewerConnection.disconnect()
            await authorConnection.disconnect()
        } catch {
            await repository.close()
            try? await local.close()
            await viewerConnection.disconnect()
            await authorConnection.disconnect()
            throw error
        }
    }

    /// This fixture deliberately makes repeated raw reads rather than using the
    /// app's presentation scheduler. It must honor the same server Retry-After.
    private func readNicknames(_ client: HTTPGroupNicknamePresentationClient, room: RoomID,
                               after: UserID? = nil, limit: Int = 1) async throws -> GroupNicknamePresentationPage {
        for attempt in 0..<5 {
            do { return try await client.read(roomID: room, afterUserID: after, limit: limit) }
            catch ProfilePresentationError.throttled(let delay) {
                guard attempt < 4, delay.isFinite, delay >= 0, delay <= 20 else {
                    throw ProfilePresentationError.throttled(retryAfter: delay)
                }
                try await Task.sleep(for: .seconds(max(0.05, delay)))
            }
        }
        throw ResourceLiveFailure.processing
    }

    private func verifyPersistentSend(_ fixture: LiveAccountFixture, author: AuthCredentials, room: RoomID,
                                        media: MediaID, source: URL, sample: RoomResourceSample,
                                        checksum: ResourceChecksum, bytes: Int64, directory: URL,
                                        transport: ProtobufSyncTransport, connection: TLSFrameConnection) async throws -> MessageOperationAcceptance {
        let root = directory.appendingPathComponent("persistent-upload")
        let binding = LocalInstallationBinding(value: UUID()), id = UUID()
        let intent = try SendIntent(id: UUID(), roomID: room, clientMessageID: .init(uuid: UUID()),
            text: "Frozen cloud send \(sample.contentType)", attachmentJobIDs: [id])
        let scope = AccountStorageScope(incarnation: UUID(), accountID: author.userID,
            directory: root.appendingPathComponent("support"), cacheDirectory: root.appendingPathComponent("cache"))
        let database = root.appendingPathComponent("account.sqlite")
        let http = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
        let control = try HTTPResourceUploadClient(endpoint: fixture.url("api/resource-uploads"), credentials: ResourceLiveCredentials(value: author), transport: http)
        let first = try GRDBLocalSyncStore(databaseURL: database, installationBinding: binding, userID: author.userID)
        let center = try await ResourceCenter.make(scope: scope, store: first)
        let engine = ResourceTransferEngine(store: first, control: control, executor: URLSessionResourcePlanExecutor(session: fixture.http), resources: center)
        let request: ResourceUploadRequest
        let locator: ResourceUploadLocator
        do {
            try await center.attachUploads(engine)
            let asset = try await center.importLocal(at: source, displayName: .init(sample.filename), contentType: .init(sample.contentType), purpose: .messageDraft(room))
            request = try .init(operationID: .init(uuid: UUID()), mediaID: media, usage: .messageAttachment(room),
                contentType: sample.contentType, byteCount: bytes, checksum: checksum, displayName: asset.displayName)
            print("Live frozen stage \(sample.contentType): freeze.")
            try await engine.prepareSend(intent, resources: [.init(id: id, request: request, localAssetID: asset.id)])
            #expect(try await first.preparingSendIntents(in: room) == [intent])
            #expect(try await first.dueOperationWork(now: Date(), kinds: [.sendMessage]).isEmpty)
            await #expect(throws: ResourceJournalError.dependencyNotReady) { try await first.handOffSendIntent(intent.id) }
            print("Live frozen stage \(sample.contentType): create.")
            let created = try await engine.resume(id: id)
            locator = try #require(created.session?.locator)
            #expect(created.id == id && created.request == request && created.stage == .transferring)
            await engine.close(); await center.close(); try await first.close()
        } catch { await engine.close(); await center.close(); try? await first.close(); throw error }
        let reopened = try GRDBLocalSyncStore(databaseURL: database, installationBinding: binding, userID: author.userID)
        let restoredCenter = try await ResourceCenter.make(scope: scope, store: reopened)
        let restored = ResourceTransferEngine(store: reopened, control: control, executor: URLSessionResourcePlanExecutor(session: fixture.http), resources: restoredCenter)
        do {
            try await restoredCenter.attachUploads(restored)
            var job = try #require(try await reopened.resourceTransfer(id: id))
            #expect(job.request == request && job.session?.locator == locator)
            #expect(try await reopened.preparingSendIntents(in: room) == [intent])
            let deadline = ContinuousClock.now + .seconds(90)
            while job.stage != .ready {
                try #require(ContinuousClock.now < deadline && !job.needsAttention && ![.cancelled, .expired, .rejected].contains(job.stage))
                let delay = job.retryAt.timeIntervalSinceNow
                if delay > 0 {
                    try #require(delay <= 20)
                    try await Task.sleep(for: .seconds(delay))
                }
            print("Live frozen stage \(sample.contentType): upload-resume.")
                do { job = try await restored.resume(id: id) }
                catch {
                    let pending = try #require(try await reopened.resourceTransfer(id: id))
                    guard !pending.needsAttention, pending.retryAt > Date() else { throw error }
                    job = pending
                }
            }
            #expect(job.request == request && job.id == id && job.session?.locator == locator && job.session?.resourceState == .ready)
            print("Live frozen stage \(sample.contentType): handoff.")
            #expect(try await reopened.handOffSendIntent(intent.id) == intent.clientMessageID)
            #expect(try await reopened.handOffSendIntent(intent.id) == intent.clientMessageID)
            let due = try await reopened.dueOperationWork(now: Date(), kinds: [.sendMessage])
            try #require(due.count == 1)
            let workID = try #require(due.first?.id)
            let frozen = try await reopened.messageSendCommand(workID: workID)
            #expect(frozen.command.clientMessageID == intent.clientMessageID && frozen.command.text == intent.text)
            #expect(frozen.command.media.map(\.mediaID) == [media])
            let remote = DroppedResourceSendReceipt(client: .init(transport: transport, connection: connection))
            let sender = MessageSendOperationService(accountID: author.userID, store: reopened, client: remote)
            let sendDeadline = ContinuousClock.now + .seconds(60)
            while true {
                let work = try #require(try await reopened.operationWork(id: workID))
                if work.execution == .committed { break }
                if ![.ready, .backingOff].contains(work.scheduling) {
                    print("Live frozen unexpected scheduling: \(work.scheduling.rawValue), execution: \(work.execution.rawValue), action: \(work.nextAction.rawValue), code: \(work.lastErrorCode ?? "none")")
                }
                try #require(ContinuousClock.now < sendDeadline && [.ready, .backingOff].contains(work.scheduling))
                let delay = work.nextActionAt.timeIntervalSinceNow
                if delay > 0 { try #require(delay <= 20); try await Task.sleep(for: .seconds(delay)) }
                guard case .claimed(let claim) = try await reopened.claimOperationWork(id: workID, ownerID: UUID(), action: work.nextAction, now: Date()) else {
                    throw OperationWorkError.invalidTransition
                }
            print("Live frozen stage \(sample.contentType): message-execute.")
                try await sender.execute(claim)
                #expect(try await reopened.messageSendCommand(workID: workID) == frozen)
            }
            #expect(await remote.droppedReceipts == 1)
            #expect(await remote.submissions == 1)
            #expect(await remote.recoveries >= 1)
            let acceptance = try #require(await remote.confirmedAcceptance)
            #expect(try await reopened.submittedSendIntents(in: room).first?.status == .acceptedAwaitingProjection)
            let page = try await transport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 100)
            print("Live frozen stage \(sample.contentType): projection.")
            _ = try await reopened.applyGroupEventPage(page)
            let matching = try await reopened.messages(in: room).filter { $0.media.contains { $0.mediaID == media } }
            #expect(matching.count == 1 && matching.first?.messageID == acceptance.messageID && matching.first?.text == intent.text)
            #expect(matching.first?.mediaPresentations.first?.resourceDescriptor?.durationMilliseconds == sample.durationMilliseconds)
            #expect(try await reopened.submittedSendIntents(in: room).isEmpty)
            try await restored.releaseFinishedSources(id: id)
            await restored.close(); await restoredCenter.close(); try await reopened.close()
            print("Live frozen send \(sample.contentType): pending intent, dependency gate, reopen, lost receipt, original query and single projection passed.")
            return acceptance
        } catch { await restored.close(); await restoredCenter.close(); try? await reopened.close(); throw error }
    }

    private enum RoomResourceSample: Equatable {
        case text, audio, video
        var contentType: String { switch self { case .text: "text/plain"; case .audio: "audio/wav"; case .video: "video/mp4" } }
        var filename: String { switch self { case .text: "验收文件.txt"; case .audio: "验收音频.wav"; case .video: "验收视频.mp4" } }
        var category: ResourceCategory { switch self { case .text: .file; case .audio: .audio; case .video: .video } }
        var durationMilliseconds: Int64? { switch self { case .text: nil; case .audio: 2000; case .video: 500 } }
        func payload() throws -> Data {
            switch self {
            case .text: return Data("a verified room attachment".utf8)
            case .audio:
                var result = Data()
                func text(_ value: String) { result.append(Data(value.utf8)) }
                func number<T: FixedWidthInteger>(_ value: T) { var little = value.littleEndian; withUnsafeBytes(of: &little) { result.append(contentsOf: $0) } }
                text("RIFF"); number(UInt32(32036)); text("WAVEfmt "); number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
                number(UInt32(8000)); number(UInt32(16000)); number(UInt16(2)); number(UInt16(16)); text("data"); number(UInt32(32000)); result.append(Data(repeating: 0, count: 32000))
                return result
            case .video:
                // A real FFmpeg-generated 64x48, 10 fps, 0.5 s MPEG-4 sample.
                return try #require(Data(base64Encoded: "AAAAHGZ0eXBpc29tAAACAGlzb21pc28ybXA0MQAAAAhmcmVlAAAAX21kYXQAAAGzABAHAAABthDAowVDbA8Atjbb+Ntv422/jbb+Ntv422/jbb+Ntv422/jbb+Ntv38AAAG2UeBH/98AAAG2UsBH/98AAAG2U+BH/98AAAG2VMBH/98AAANnbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAAfQAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAApJ0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAAfQAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAAAwAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAH0AAAAAAABAAAAAAIKbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAoAAAAFABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABtW1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAXVzdGJsAAAA6XN0c2QAAAAAAAAAAQAAANltcDR2AAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAMABIAAAASAAAAAAAAAABEkxhdmM2My4xLjEwMiBtcGVnNAAAAAAAAAAAAAAAAAAAGP//AAAAX2VzZHMAAAAAA4CAgE4AAQAEgICAQCARAAAAAAMNQAAABXAFgICALgAAAbABAAABtYkTAAABAAAAASAAxI2IAFUCBAYUYwAAAbJMYXZjNjMuMS4xMDIGgICAAQIAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAMNQAAABXAAAAAYc3R0cwAAAAAAAAABAAAABQAABAAAAAAUc3RzcwAAAAAAAAABAAAAAQAAABxzdHNjAAAAAAAAAAEAAAABAAAABQAAAAEAAAAoc3RzegAAAAAAAAAAAAAABQAAADMAAAAJAAAACQAAAAkAAAAJAAAAFHN0Y28AAAAAAAAAAQAAACwAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYzLjEuMTAy"))
            }
        }
    }

    private func verifyMessageDownload(_ fixture: LiveAccountFixture, author: AuthCredentials, recipient: AuthCredentials,
                                       room: RoomID, transport: ProtobufSyncTransport, connection: TLSFrameConnection,
                                       recipientTransport: ProtobufSyncTransport, directory: URL, sample: RoomResourceSample) async throws {
        let directory = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let http = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
        let credentials = ResourceLiveCredentials(value: recipient)
        let bytes = try sample.payload(), media = MediaID(uuid: UUID())
        let file = directory.appendingPathComponent("attachment.txt")
        try bytes.write(to: file)
        let checksum = try ResourceChecksum(value: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let sent = try await verifyPersistentSend(fixture, author: author, room: room, media: media, source: file,
            sample: sample, checksum: checksum, bytes: Int64(bytes.count), directory: directory, transport: transport, connection: connection)
        let message = MediaMessageLocation(roomID: room, messageID: sent.messageID)
        let resolver = try HTTPMediaDownloadTargetResolver(endpoint: fixture.url("api/resource-downloads"), credentials: credentials, transport: http)
        let target = try await resolver.resolveDownloadTarget(mediaID: media, message: message)
        #expect(target.expectedByteCount == Int64(bytes.count) && target.checksum == checksum)
        let backgroundGrant = try #require(target.backgroundDownloadAuthorization)
        #expect(backgroundGrant.checksum == checksum && backgroundGrant.expectedByteCount == Int64(bytes.count))
        let downloaded = directory.appendingPathComponent("downloaded-attachment.txt")
        try await URLSessionMediaByteTransfer(session: fixture.http).download(target: target, destinationURL: downloaded)
        #expect(try Data(contentsOf: downloaded) == bytes)
        let localRoot = directory.appendingPathComponent("resource-center")
        let local = try GRDBLocalSyncStore(databaseURL: localRoot.appendingPathComponent("account.sqlite"),
            installationBinding: .init(value: UUID()), userID: recipient.userID)
        let center = try await ResourceCenter.make(scope: .init(incarnation: UUID(), accountID: recipient.userID,
            directory: localRoot.appendingPathComponent("support"), cacheDirectory: localRoot.appendingPathComponent("cache")), store: local)
        do {
            let query = try HTTPRoomResourceDirectoryClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
            let page = try #require(try await center.synchronize(roomID: room, query: .init(category: sample.category), using: query))
            let resource = try #require(page.items.first { $0.descriptor.key.mediaID == media })
            let key = resource.descriptor.key
            #expect(resource.descriptor.checksum == checksum && resource.descriptor.byteCount == bytes.count)
            #expect(resource.descriptor.durationMilliseconds == sample.durationMilliseconds)
            #expect(resource.descriptor.pixelWidth == (sample == .video ? 64 : nil))
            #expect(resource.descriptor.pixelHeight == (sample == .video ? 48 : nil))
            #expect(try await center.details(for: key)?.sources.first?.location == message)
            guard case .queued = try await center.prepareMessageDownload(mediaID: media, message: message) else {
                throw ResourceLiveFailure.processing
            }
            let cache = try await center.downloadCache(using: .init(targetResolver: resolver, byteTransfer: URLSessionMediaByteTransfer(session: fixture.http)))
            let cached = try await cache.download(.init(mediaID: media), message: message)
            let lease = try await cached.borrowFile()
            #expect(try Data(contentsOf: lease.fileURL) == bytes)
            try await center.setRetained(true, variant: .init(resource: key))
            #expect(try await center.planCleanup().fileIDs.isEmpty)
            #expect(try await center.storageSnapshot().bytes(for: .retained) > 0)
            await lease.release()
            try await center.setRetained(false, variant: .init(resource: key))
            let cleanup = try await center.planCleanup()
            #expect(cleanup.fileIDs.count == 1)
            #expect(try await center.commitCleanup(cleanup).deletedCount == 1)
            #expect(try await center.storageSnapshot().totalBytes == 0)
            #expect(try await center.details(for: key)?.variants.first?.localState == .needsDownload)
            let restored = try await cache.download(.init(mediaID: media), message: message)
            let restoredLease = try await restored.borrowFile()
            #expect(try Data(contentsOf: restoredLease.fileURL) == bytes)
            await restoredLease.release()
            // Observe the real withdrawal through the same TLS event path the
            // app uses, rather than directly manufacturing a local tombstone.
            _ = try await resourceWithdraw(fixture,account:author,roomID:room,messageID:sent.messageID,expectedMessageRevision:1)
            let events = try await recipientTransport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 100)
            _ = try await local.applyGroupEventPage(events)
            #expect(try await center.details(for: key) == nil)
            await #expect(throws: ResourceStorageError.unavailable) { try await restored.borrowFile() }
            await #expect(throws: ClientMediaTransferError.serverStatus(404)) {
                _ = try await resolver.resolveDownloadTarget(mediaID: media, message: message)
            }
            await center.close(); try await local.close()
        } catch { await center.close(); try? await local.close(); throw error }
        print("Live resource center \(sample.contentType): cold upload recovery, trusted metadata, directory, queued download, borrow, retention, cleanup, redownload and TLS withdrawal revocation passed.")
        print("Live resource: room attachment uses a checked download plan; withdrawal stops new capability issuance.")
    }

    private func verifyJoinReview(_ fixture: LiveAccountFixture, manager: AuthCredentials,
                                  ordinary: AuthCredentials, room: RoomID) async throws {
        let applicant = try await fixture.register().credentials
        let http = URLSessionGroupInvitationHTTPTransport(session: fixture.http)
        let ownerInvites = try HTTPGroupInvitationClient(baseURL: fixture.url(""),
            credentials: ResourceLiveCredentials(value: manager), transport: http)
        let applicantInvites = try HTTPGroupInvitationClient(baseURL: fixture.url(""),
            credentials: ResourceLiveCredentials(value: applicant), transport: http)
        let bytesHTTP=URLSessionMediaEdgeHTTPTransport(session:fixture.http)
        let ownerOperations=try HTTPInvitationOperationClient(baseURL:fixture.url(""),credentials:ResourceLiveCredentials(value:manager),transport:bytesHTTP)
        let applicantOperations=try HTTPInvitationOperationClient(baseURL:fixture.url(""),credentials:ResourceLiveCredentials(value:applicant),transport:bytesHTTP)
        let baseline=try await ownerOperations.baseline(roomID:room)
        let created=try await resourceInvitation(ownerOperations,account:manager,room:room,action:.create(lifetimeSeconds:600,maximumApprovedUses:10,expectedMembershipRevision:baseline.membershipRevision))
        guard case .applied(.inviteCreated(let inviteID,_,_,_))=created.outcome else {throw ResourceLiveFailure.presentation}
        let invite=try #require(try await ownerInvites.activeInvites(roomID:room).first(where:{$0.inviteID==inviteID}))
        let bearer=GroupInvitationSecretAuthorization(secret:invite.secret)
        let submitted=try await resourceInvitation(applicantOperations,account:applicant,room:room,action:.submit(inviteID:inviteID,tokenDigest:bearer.tokenDigest,note:"Review fixture"),authorization:bearer)
        guard case .applied(.requestSubmitted(let requestID,_))=submitted.outcome else {throw ResourceLiveFailure.presentation}
        let pending=try await ownerInvites.pendingRequests(roomID:room,cursor:nil,pageSize:100)
        let request=try #require(pending.requests.first(where:{$0.requestID==requestID}))
        #expect(pending.requests.map(\.requestID)==[requestID]);#expect(request.applicantUserID==applicant.userID)
        let ownerProfiles = try HTTPProfilePresentationClient(endpoint: fixture.url("api/profile-presentations/batch"),
            credentials: ResourceLiveCredentials(value: manager), transport: bytesHTTP)
        let memberProfiles = try HTTPProfilePresentationClient(endpoint: fixture.url("api/profile-presentations/batch"),
            credentials: ResourceLiveCredentials(value: ordinary), transport: bytesHTTP)
        let memberKey = ProfileViewLookupKey(userID: applicant.userID, context: .room(room))
        let granted = try await readReviewPage(ownerProfiles, keys: [request.presentationKey, memberKey])
        #expect(granted.presentations.count == 1 && granted.presentations[request.presentationKey]?.lease.key == request.presentationKey)
        #expect(granted.unavailable == [memberKey])
        let denied = try await readReviewPage(memberProfiles, keys: [request.presentationKey])
        #expect(denied.unavailable == [request.presentationKey] && denied.presentations.isEmpty)
        let cancelled=try await resourceInvitation(applicantOperations,account:applicant,room:room,action:.cancel(requestID:request.requestID))
        #expect(cancelled.outcome == .applied(.requestCancelled(requestID:request.requestID)))
        let after = try await readReviewPage(ownerProfiles, keys: [request.presentationKey])
        #expect(after.unavailable == [request.presentationKey] && after.presentations.isEmpty)
        let resubmitted = try await resourceInvitation(applicantOperations, account: applicant, room: room,
            action: .submit(inviteID: inviteID, tokenDigest: bearer.tokenDigest, note: "Rejection fixture"), authorization: bearer)
        guard case .applied(.requestSubmitted(let secondRequest, _)) = resubmitted.outcome else { throw ResourceLiveFailure.presentation }
        let rejectionBaseline = try await ownerOperations.baseline(roomID: room)
        let rejected = try await resourceInvitation(ownerOperations, account: manager, room: room,
            action: .decide(requestID: secondRequest, decision: .reject, expectedMembershipRevision: rejectionBaseline.membershipRevision))
        #expect(rejected.outcome == .applied(.requestDecided(requestID: secondRequest, decision: .reject, membershipRevision: nil)))
        print("Live resource: owner rejected the real join request without changing membership.")
        // Rejection is terminal for this applicant/invitation. Use a distinct
        // actual account for approval rather than reopening the rejected fact.
        let approvalApplicant = try await fixture.register().credentials
        let approvalOperations = try HTTPInvitationOperationClient(baseURL: fixture.url(""),
            credentials: ResourceLiveCredentials(value: approvalApplicant), transport: bytesHTTP)
        let submittedForApproval = try await resourceInvitation(approvalOperations, account: approvalApplicant, room: room,
            action: .submit(inviteID: inviteID, tokenDigest: bearer.tokenDigest, note: "Approval fixture"), authorization: bearer)
        guard case .applied(.requestSubmitted(let approvalRequest, _)) = submittedForApproval.outcome else { throw ResourceLiveFailure.presentation }
        let reviewBaseline = try await ownerOperations.baseline(roomID: room)
        let approved = try await resourceInvitation(ownerOperations, account: manager, room: room,
            action: .decide(requestID: approvalRequest, decision: .approve, expectedMembershipRevision: reviewBaseline.membershipRevision))
        guard case .applied(.requestDecided(let decided, let decision, let revision)) = approved.outcome else { throw ResourceLiveFailure.presentation }
        #expect(decided == approvalRequest && decision == .approve && revision == reviewBaseline.membershipRevision + 1)
        let memberConnection = try connection(authorSupplements: false)
        do {
            let session = try await authenticate(memberConnection, approvalApplicant)
            let transport = ProtobufSyncTransport(wire: memberConnection, protocolVersion: session.protocolVersion)
            let roster = try await transport.listRoomMembers(roomID: room, cursor: nil, pageSize: 100)
            #expect(roster.members.contains { $0.userID == approvalApplicant.userID })
            #expect(!roster.members.contains { $0.userID == applicant.userID })
            await memberConnection.disconnect()
        } catch { await memberConnection.disconnect(); throw error }
        let finalBaseline = try await ownerOperations.baseline(roomID: room)
        let revoked = try await resourceInvitation(ownerOperations, account: manager, room: room,
            action: .revoke(inviteID: inviteID, expectedMembershipRevision: finalBaseline.membershipRevision))
        #expect(revoked.outcome == .applied(.inviteRevoked(inviteID: inviteID)))
        #expect(try await ownerInvites.activeInvites(roomID: room).allSatisfy { $0.inviteID != inviteID })
        print("Live resource: join request cancellation, rejection, owner approval, actual member roster and invitation revocation passed.")
    }

    private func readReviewPage(_ client: HTTPProfilePresentationClient,
                                keys: [ProfileViewLookupKey]) async throws -> ProfilePresentationBatch {
        // This raw HTTP exercise has no UI repository to schedule Retry-After.
        // Honor only an explicit overload response; authorization failures and
        // per-item retryable results still fail the assertions unchanged.
        for attempt in 0..<3 {
            do { return try await client.readPresentations(keys) }
            catch ProfilePresentationError.throttled(let retryAfter) where attempt < 2 && retryAfter <= 5 {
                print("Live resource: profile HTTP honored Retry-After before its bounded retry.")
                try await Task.sleep(for: .seconds(retryAfter + 0.05))
            }
        }
        throw ResourceLiveFailure.timeout
    }

    private func updateNickname(_ fixture: LiveAccountFixture, author: AuthCredentials, room: RoomID,
                                expectedRevision: Int?, name: String?) async throws {
        let client = try HTTPNameOperationClient(
            endpoint: fixture.url("api/profile-presentations"),
            credentials: ResourceLiveCredentials(value: author),
            transport: URLSessionPushEndpointHTTPTransport(session: fixture.http))
        let revision: ProfileRevision?
        if let expectedRevision {
            revision = try #require(ProfileRevision(rawValue: UInt64(expectedRevision)))
        } else { revision = nil }
        let command = try GroupNicknameUpdateCommand(actorUserID: author.userID,
            roomID: room, operationID: .init(uuid: UUID()), expectedRevision: revision,
            nickname: name, firstSubmissionDeadlineMilliseconds: UInt64(Date().timeIntervalSince1970 * 1000) + 600_000)
        let proof = try await client.submit(command)
        try FrozenNameOperation.group(command).validate(.group(proof))
        guard case .committed(let value) = proof.outcome else { throw ResourceLiveFailure.presentation }
        #expect(value.groupNickname == command.nickname)
        // Recovery must verify the same frozen identity and fingerprint, without
        // replacing its original deadline or authorizing another write.
        let recovery = try GroupNicknameRecoveryRequest(identity: command.identity,
            fingerprint: command.fingerprint, action: .query)
        guard case .receipt(let original) = try await client.recover(recovery) else {
            throw ResourceLiveFailure.presentation
        }
        #expect(original == proof)
    }

    private func seedRoom(_ fixture: LiveAccountFixture, viewer: UserID, author: UserID) async throws -> RoomID {
        var request = URLRequest(url: fixture.url("__fixture__/room"))
        request.httpMethod = "POST"
        let token: String = try #require(ProcessInfo.processInfo.environment["IM_LIVE_RESOURCE_FIXTURE_TOKEN"])
        request.setValue(token, forHTTPHeaderField: "X-Resource-Fixture")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["viewer": viewer.rawValue, "author": author.rawValue])
        let (data, response) = try await fixture.http.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        return try RoomID(#require(JSONDecoder().decode([String: String].self, from: data)["roomID"]))
    }

    private func connection(authorSupplements: Bool, scheduler: AccountWorkScheduler? = nil) throws -> TLSFrameConnection {
        let environment = ProcessInfo.processInfo.environment
        let port = try #require(environment["IM_LIVE_RESOURCE_GATEWAY_PORT"].flatMap(UInt16.init).flatMap(NWEndpoint.Port.init(rawValue:)))
        let ca = try Data(contentsOf: URL(fileURLWithPath: #require(environment["IM_LIVE_ACCOUNT_CA_DER"])))
        return TLSFrameConnection(connectionFactory: {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
            sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, protocolTrust, complete in
                let trust = sec_trust_copy_ref(protocolTrust).takeRetainedValue()
                guard let anchor = SecCertificateCreateWithData(nil, ca as CFData),
                      SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
                      SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                      SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, "localhost" as CFString)) == errSecSuccess,
                      SecTrustEvaluateWithError(trust, nil) else { complete(false); return }
                complete(true)
            }, .global(qos: .utility))
            let network = NWConnection(host: "localhost", port: port, using: NWParameters(tls: tls, tcp: .init()))
            return NetworkTLSByteConnection(connection: network, queue: .global(qos: .utility))
        }, frameLimits: try .init(maximumPayloadBytes: 65_536, acceptedVersions: [0, UInt8(IMProtocolVersion.current)]),
           requestTimeout: .seconds(10), supportsAuthorPresentationDelta: authorSupplements, workScheduler: scheduler)
    }

    private func authenticate(_ connection: TLSFrameConnection, _ credentials: AuthCredentials) async throws -> AuthenticatedClientSession {
        try await connection.connectAndAuthenticate(accessToken: credentials.accessToken,
            deviceID: credentials.deviceID, supportedCapabilityProfiles: ["base"])
    }

    private func bounded<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask { try await Task.sleep(for: .seconds(8)); throw ResourceLiveFailure.timeout }
            defer { group.cancelAll() }
            return try await #require(group.next())
        }
    }

    private func checkAvatar(at url: URL) throws {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 128 && image.height == 128)
    }
}

func liveAvatarPreviews(replacement: Bool = false) throws -> ResourceClientPreviews {
    func jpeg(_ side: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: replacement ? 0.9 : 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }
    return try .init(thumbnailJPEG: jpeg(128), posterJPEG: jpeg(256))
}

private struct ResourceLiveCredentials: ClientMediaEdgeCredentialProvider, ClientPushEndpointCredentialProvider {
    let value: AuthCredentials
    func mediaEdgeCredentials() -> ClientMediaEdgeCredentials { .init(accessToken: value.accessToken, deviceID: value.deviceID) }
    func pushEndpointCredentials() -> ClientPushEndpointCredentials { .init(accessToken: value.accessToken, deviceID: value.deviceID) }
}

private struct SlowResourceUploadState: Decodable {
    let hits: Int, bodyBytesRead: Int, completed: Int, active: Int, expired: Int
    let waiting: Bool, released: Bool
}

private enum ResourceLiveFailure: Error { case processing, presentation, revocation, timeout }
private struct ResourceLiveOpenedRoom {let roomID:RoomID}
private func resourceOpenDirect(_ fixture:LiveAccountFixture,account:AuthCredentials,target:UserID) async throws -> ResourceLiveOpenedRoom {
    let client=try HTTPDirectRoomOperationClient(baseURL:fixture.url(""),credentials:ResourceLiveCredentials(value:account),transport:URLSessionMediaEdgeHTTPTransport(session:fixture.http))
    let command=try DirectRoomOperationCommand(actorUserID:account.userID,operationID:.init(uuid:UUID()),targetUserID:target,firstSubmissionDeadlineMilliseconds:UInt64(Date().timeIntervalSince1970*1000)+600000)
    guard case .receipt(let proof)=try await client.submit(command),proof.validates(command:command),case .opened(let room,_)=proof.outcome else {throw ResourceLiveFailure.presentation};return .init(roomID:room)
}
private func resourceRelationship(_ fixture:LiveAccountFixture,account:AuthCredentials,target:UserID,action:RelationshipAction) async throws {
    let client=try HTTPSocialOperationClient(baseURL:fixture.url(""),credentials:ResourceLiveCredentials(value:account),transport:URLSessionMediaEdgeHTTPTransport(session:fixture.http))
    let baseline=try await client.baseline(targetUserID:target)
    let command=try SocialOperationCommand(identity:.init(accountID:account.userID,scope:.userPair(account.userID,target),operation:.relationship(.init(uuid:UUID()))),action:.relationship(action),expectedRevision:baseline.relationshipRevision,firstSubmissionDeadlineMilliseconds:UInt64(Date().timeIntervalSince1970*1000)+600000)
    guard case .receipt(let proof)=try await client.submit(command),proof.validates(command:command),case .applied=proof.outcome else {throw ResourceLiveFailure.presentation}
}
private func resourceBlock(_ fixture:LiveAccountFixture,account:AuthCredentials,target:UserID) async throws {
    let client=try HTTPSocialOperationClient(baseURL:fixture.url(""),credentials:ResourceLiveCredentials(value:account),transport:URLSessionMediaEdgeHTTPTransport(session:fixture.http))
    let baseline=try await client.baseline(targetUserID:target)
    let command=try SocialOperationCommand(identity:.init(accountID:account.userID,scope:.userPair(account.userID,target),operation:.userBlock(.init(uuid:UUID()))),action:.userBlock(.block),expectedRevision:baseline.blockRevision,firstSubmissionDeadlineMilliseconds:UInt64(Date().timeIntervalSince1970*1000)+120000)
    guard case .receipt(let proof)=try await client.submit(command),proof.validates(command:command),case .applied(.userBlock(isBlocked:true,revision:_))=proof.outcome else {throw ResourceLiveFailure.presentation}
}
/// Fault injection is after a real TLS submission and server acceptance. Only
/// the caller's first receipt is lost; reconciliation still uses the real peer.
private actor DroppedResourceSendReceipt: MessageSendOperationClient {
    let client: ProtobufMessageSendOperationClient
    private(set) var submissions = 0
    private(set) var recoveries = 0
    private(set) var droppedReceipts = 0
    private(set) var confirmedAcceptance: MessageOperationAcceptance?
    init(client: ProtobufMessageSendOperationClient) { self.client = client }
    func submit(_ command: MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult {
        submissions += 1
        let result = try await client.submit(command)
        if droppedReceipts == 0, case .receipt(let receipt) = result, case .accepted = receipt.outcome {
            droppedReceipts += 1
            throw MessageSendTransportError.outcomeUnknown
        }
        return result
    }
    func recover(_ request: MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult {
        recoveries += 1
        let result = try await client.recover(request)
        if case .receipt(let receipt) = result, case .accepted(let acceptance) = receipt.outcome { confirmedAcceptance = acceptance }
        return result
    }
}

private func resourceSend(_ fixture:LiveAccountFixture,client: ProtobufMessageSendOperationClient,account:AuthCredentials,roomID:RoomID,clientMessageID:ClientMessageID,text:String,media:[MediaReference],mentions:[MentionTarget]) async throws -> MessageOperationAcceptance {
    let command=try MessageSendOperationCommand(command:.init(roomID:roomID,senderUserID:account.userID,clientMessageID:clientMessageID,text:text,media:media,mentions:mentions,limits:.init(maxUTF8Bytes:4096)),firstSubmissionDeadlineMilliseconds:UInt64(Date().timeIntervalSince1970*1000)+86400000)
    guard case .receipt(let proof)=try await client.submit(command),try proof.validates(identity:command.identity,fingerprint:command.fingerprint),case .accepted(let value)=proof.outcome else {throw ResourceLiveFailure.presentation};return value
}
private func resourceWithdraw(_ fixture:LiveAccountFixture,account:AuthCredentials,roomID:RoomID,messageID:MessageID,expectedMessageRevision:UInt64) async throws {
    let client=try HTTPMessageMutationOperationClient(baseURL:fixture.url(""),credentials:ResourceLiveCredentials(value:account),transport:URLSessionMediaEdgeHTTPTransport(session:fixture.http))
    let command=try MessageWithdrawalOperationCommand(command:.init(roomID:roomID,actorUserID:account.userID,operationID:.init(uuid:UUID()),messageID:messageID,expectedMessageRevision:expectedMessageRevision),firstSubmissionDeadlineMilliseconds:UInt64(Date().timeIntervalSince1970*1000)+600000)
    guard case .receipt(let proof)=try await client.submit(.withdraw(command)),try proof.validates(identity:command.identity,fingerprint:command.fingerprint),case .committed=proof.outcome else {throw ResourceLiveFailure.presentation}
}
private func resourceInvitation(_ client:HTTPInvitationOperationClient,account:AuthCredentials,room:RoomID,action:GroupInvitationOperationAction,authorization:GroupInvitationSecretAuthorization?=nil) async throws -> GroupInvitationOperationReceipt {
    let reference:OperationReference
    switch action.kind {case .groupInvite:reference = .groupInvite(.init(uuid:UUID()));case .groupJoinRequest:reference = .groupJoinRequest(.init(uuid:UUID()));case .groupJoinDecision:reference = .groupJoinDecision(.init(uuid:UUID()));default:throw ResourceLiveFailure.presentation}
    let intent=try GroupInvitationOperationIntent(identity:.init(accountID:account.userID,scope:.room(room),operation:reference),action:action,confirmedUntilMilliseconds:UInt64(Date().timeIntervalSince1970*1000)+120000)
    guard case .admitted(let admission)=try await client.admit(.init(intent:intent,secretAuthorization:authorization)) else {throw ResourceLiveFailure.presentation}
    let submission=try GroupInvitationSubmission(command:.init(intent:intent,admission:admission),secretAuthorization:authorization)
    guard case .receipt(let proof)=try await client.submit(submission),proof.validates(intent:intent) else {throw ResourceLiveFailure.presentation};return proof
}
extension LiveResourceAuthorTests {
    @Test("real group avatar upload, byte presentation, removal and original recovery",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1" || ProcessInfo.processInfo.environment["IM_LIVE_RESOURCE_CENTER"] == "1"))
    func groupAvatarAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let owner = try await fixture.register().credentials
        let member = try await fixture.register().credentials
        let room = try await seedRoom(fixture, viewer: member.userID, author: owner.userID)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.jpg")
        let previews = try liveAvatarPreviews()
        let bytes = previews.posterJPEG
        try bytes.write(to: source)
        let media = MediaID(uuid: UUID())
        let credentials = ResourceLiveCredentials(value: owner)
        let http = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
        let upload = try HTTPResourceUploadClient(endpoint: fixture.url("api/resource-uploads"), credentials: credentials, transport: http)
        let checksum = try ResourceChecksum(value: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        var uploadSession = try await upload.create(.init(operationID: .init(uuid: UUID()), mediaID: media,
            usage: .groupAvatar(room), contentType: "image/jpeg", byteCount: Int64(bytes.count), checksum: checksum,
            clientImageDimensions: previews.posterDimensions, clientPreviews: previews))
        let limit = ContinuousClock.now + .seconds(45)
        while let plan = try await upload.target(uploadSession) {
            guard ContinuousClock.now < limit else { throw ResourceLiveFailure.processing }
            try await URLSessionResourcePlanExecutor(session: fixture.http).upload(fileURL: source, plan: plan)
            if plan.mode == .httpPut { break }
            uploadSession = try await upload.status(uploadSession.locator)
        }
        uploadSession = try await upload.finalize(uploadSession)
        while uploadSession.resourceState != .ready {
            guard ContinuousClock.now < limit, uploadSession.state != .failed, uploadSession.resourceState != .rejected else {
                throw ResourceLiveFailure.processing
            }
            try await Task.sleep(for: .milliseconds(200))
            uploadSession = try await upload.status(uploadSession.locator)
        }
        let commands = try HTTPGroupAvatarCommandClient(roomsEndpoint: fixture.url("api/rooms"),
            actorUserID: owner.userID, credentials: credentials, transport: http)
        let ownerViews = try HTTPGroupAvatarPresentationClient(roomsEndpoint: fixture.url("api/rooms"),
            actorUserID: owner.userID, credentials: credentials, transport: http)
        let memberViews = try HTTPGroupAvatarPresentationClient(roomsEndpoint: fixture.url("api/rooms"),
            actorUserID: member.userID, credentials: ResourceLiveCredentials(value: member), transport: http)
        var before = try await ownerViews.readGroupAvatar(roomID: room)
        for mutation in [GroupAvatarMutation.set(media), .remove] {
            let command = try GroupAvatarCommand(operationID: .init(uuid: UUID()), roomID: room,
                expectedRevision: before.state.revision, mutation: mutation)
            let result = try await commands.submitGroupAvatar(command)
            guard case .committed(let change) = result.outcome else { throw ResourceLiveFailure.presentation }
            #expect(change.state.mediaID == mutation.mediaID)
            #expect(try await commands.submitGroupAvatar(command) == result)
            #expect(try await commands.recoverGroupAvatar(.init(command: command, action: .query)).result == .committed(change))
            let visible = try await memberViews.readGroupAvatar(roomID: room)
            #expect(visible.state == change.state && !visible.canManage)
            if let avatar = visible.avatar {
                let output = directory.appendingPathComponent("downloaded.jpg")
                try await URLSessionMediaByteTransfer(session: fixture.http).download(
                    target: .init(downloadPlan: try #require(avatar.plan)), destinationURL: output)
                try checkAvatar(at: output)
            } else { #expect(mutation == .remove) }
            before = try await ownerViews.readGroupAvatar(roomID: room)
            #expect(before.state == change.state)
        }
        print("Live acceptance: group avatar real upload/processing/set/download/remove/recover passed.")
    }

    @Test("real voluntary group exit, owner protection and original recovery",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1"))
    func voluntaryGroupExitAcceptance() async throws {
        let fixture = try LiveAccountFixture(); defer { fixture.close() }
        let owner = try await fixture.register().credentials
        let member = try await fixture.register().credentials
        let room = try await seedRoom(fixture, viewer: member.userID, author: owner.userID)
        let socket = try connection(authorSupplements: false)
        let memberSocket = try connection(authorSupplements: false)
        do {
            let session = try await authenticate(socket, owner)
            let memberSession = try await authenticate(memberSocket, member)
            let transport = ProtobufSyncTransport(wire: socket, protocolVersion: session.protocolVersion)
            let memberTransport = ProtobufSyncTransport(wire: memberSocket, protocolVersion: memberSession.protocolVersion)
            let http = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
            let ownerClient = try HTTPMembershipOperationClient(baseURL: fixture.url(""),
                credentials: ResourceLiveCredentials(value: owner), transport: http)
            let memberClient = try HTTPMembershipOperationClient(baseURL: fixture.url(""),
                credentials: ResourceLiveCredentials(value: member), transport: http)
            let baseline = try await transport.fetchRolePolicyBaseline(roomID: room)
            let ownerExit = try MembershipIntent(roomID: room, actorUserID: owner.userID,
                operationID: .init(uuid: UUID()), targetUserID: owner.userID, action: .remove,
                expectedMembershipRevision: baseline.membershipRevision, confirmedUntilMilliseconds: liveAcceptanceDeadline())
            #expect(try await ownerClient.admit(ownerExit) == .currentUnavailable(.permissionDenied))
            let intent = try MembershipIntent(roomID: room, actorUserID: member.userID,
                operationID: .init(uuid: UUID()), targetUserID: member.userID, action: .remove,
                expectedMembershipRevision: baseline.membershipRevision, confirmedUntilMilliseconds: liveAcceptanceDeadline())
            guard case .admitted(let admission) = try await memberClient.admit(intent) else { throw ResourceLiveFailure.presentation }
            let command = try MembershipOperationCommand(intent: intent, admission: admission)
            let result = try await memberClient.submit(command)
            guard case .receipt(let receipt) = result, case .changed(let change) = receipt.outcome else { throw ResourceLiveFailure.presentation }
            #expect(change.membershipRevision == baseline.membershipRevision + 1)
            #expect(try await memberClient.submit(command) == result)
            #expect(try await memberClient.recover(command, action: .query) == result)
            let roster = try await transport.listRoomMembers(roomID: room, cursor: nil, pageSize: 20)
            #expect(!roster.members.contains { $0.userID == member.userID })
            let sender = ProtobufMessageSendOperationClient(transport: memberTransport, connection: memberSocket)
            let forbidden = try MessageSendOperationCommand(command: .init(roomID: room, senderUserID: member.userID,
                clientMessageID: .init(uuid: UUID()), text: "Must fail after voluntary exit", limits: .init(maxUTF8Bytes: 4096)),
                firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            guard case .receipt(let denial) = try await sender.submit(forbidden), case .rejected = denial.outcome else {
                Issue.record("Member could send after voluntary exit"); throw ResourceLiveFailure.presentation
            }
            await memberSocket.disconnect(); await socket.disconnect()
        } catch { await memberSocket.disconnect(); await socket.disconnect(); throw error }
        print("Live acceptance: voluntary exit, original replay/recovery and immediate send denial passed.")
    }

    @Test("real moderation, member mute and removal with persisted recovery",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1"))
    func moderationAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let owner = try await fixture.register().credentials
        let member = try await fixture.register().credentials
        let room = try await seedRoom(fixture, viewer: member.userID, author: owner.userID)
        let socket = try connection(authorSupplements: false)
        let memberSocket = try connection(authorSupplements: false)
        do {
            let session = try await authenticate(socket, owner)
            let memberSession = try await authenticate(memberSocket, member)
            let transport = ProtobufSyncTransport(wire: socket, protocolVersion: session.protocolVersion)
            let memberTransport = ProtobufSyncTransport(wire: memberSocket, protocolVersion: memberSession.protocolVersion)
            let sender = ProtobufMessageSendOperationClient(transport: memberTransport, connection: memberSocket)
            let sent = try await resourceSend(fixture, client: sender, account: member, roomID: room,
                clientMessageID: .init(uuid: UUID()), text: "Acceptance moderation target", media: [], mentions: [])
            let credentials = ResourceLiveCredentials(value: owner)
            let http = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
            let moderation = try HTTPMessageModerationClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
            let baseline = try await moderation.baseline(roomID: room, messageID: sent.messageID)
            let intent = try MessageModerationIntent(roomID: room, actorUserID: owner.userID, operationID: .init(uuid: UUID()),
                messageID: sent.messageID, reasonCode: .init("acceptance"), expectedMessageRevision: baseline.messageRevision,
                expectedMembershipRevision: baseline.membershipRevision, confirmedUntilMilliseconds: liveAcceptanceDeadline())
            guard case .admitted(let admission) = try await moderation.admit(intent) else { throw ResourceLiveFailure.presentation }
            let result = try await moderation.submit(.init(intent: intent, admission: admission))
            guard case .receipt(let receipt) = result, receipt.validates(intent: intent), case .redacted = receipt.outcome else {
                throw ResourceLiveFailure.presentation
            }
            #expect(try await moderation.recover(intent, action: .query) == result)
            let administration = try HTTPMemberAdministrationClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
            for action in [MemberAdministrationAction.mute(untilMilliseconds: liveAcceptanceDeadline()), .remove] {
                let current = try await transport.fetchRolePolicyBaseline(roomID: room)
                let intent = try MemberAdministrationIntent(roomID: room, actorUserID: owner.userID,
                    operationID: .init(uuid: UUID()), targetUserID: member.userID, action: action, reasonCode: .init("acceptance"),
                    expectedMembershipRevision: current.membershipRevision, confirmedUntilMilliseconds: liveAcceptanceDeadline())
                guard case .admitted(let admission) = try await administration.admit(intent) else { throw ResourceLiveFailure.presentation }
                let command = try MemberAdministrationCommand(intent: intent, admission: admission)
                let result = try await administration.submit(command)
                guard case .receipt(let receipt) = result, receipt.validates(command: command), case .applied = receipt.outcome else {
                    throw ResourceLiveFailure.presentation
                }
                #expect(try await administration.recover(command, action: .query) == result)
                let forbidden = try MessageSendOperationCommand(command: .init(roomID: room, senderUserID: member.userID,
                    clientMessageID: .init(uuid: UUID()), text: "Must be rejected after policy change", limits: .init(maxUTF8Bytes: 4096)),
                    firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
                guard case .receipt(let denial) = try await sender.submit(forbidden), case .rejected = denial.outcome else {
                    Issue.record("Muted or removed member could still send"); throw ResourceLiveFailure.presentation
                }
            }
            let roster = try await transport.listRoomMembers(roomID: room, cursor: nil, pageSize: 20)
            #expect(!roster.members.contains { $0.userID == member.userID })
            await memberSocket.disconnect(); await socket.disconnect()
        } catch { await memberSocket.disconnect(); await socket.disconnect(); throw error }
        print("Live acceptance: moderation, mute/remove original recovery and post-change send denial passed.")
    }

    @Test("real message edit, personal preferences, pin and withdrawal",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1"))
    func messageOperationAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let author = try await fixture.register().credentials
        let viewer = try await fixture.register().credentials
        let room = try await seedRoom(fixture, viewer: viewer.userID, author: author.userID)
        let socket = try connection(authorSupplements: false)
        let reader = try connection(authorSupplements: false)
        do {
            let session = try await authenticate(socket, author)
            let readerSession = try await authenticate(reader, viewer)
            let transport = ProtobufSyncTransport(wire: socket, protocolVersion: session.protocolVersion)
            let viewerTransport = ProtobufSyncTransport(wire: reader, protocolVersion: readerSession.protocolVersion)
            let sendClient = ProtobufMessageSendOperationClient(transport: transport, connection: socket)
            let send = try MessageSendOperationCommand(command: .init(roomID: room, senderUserID: author.userID,
                clientMessageID: .init(uuid: UUID()), text: "Acceptance original", limits: .init(maxUTF8Bytes: 4096)),
                firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            let submitted = try await sendClient.submit(send)
            guard case .receipt(let original) = submitted, case .accepted(let sent) = original.outcome else {
                throw ResourceLiveFailure.presentation
            }
            #expect(try await sendClient.submit(send) == submitted)
            #expect(try await sendClient.recover(.init(identity: send.identity, fingerprint: send.fingerprint,
                domainFingerprint: send.command.fingerprint)) == submitted)
            let http = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
            let credentials = ResourceLiveCredentials(value: author)
            let mutations = try HTTPMessageMutationOperationClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
            let edit = try MessageEditOperationCommand(command: .init(roomID: room, actorUserID: author.userID,
                operationID: .init(uuid: UUID()), messageID: sent.messageID, expectedMessageRevision: 1,
                text: "Acceptance edited", maximumUTF8Bytes: 4096), firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            let edited = try await mutations.submit(.edit(edit))
            guard case .receipt(let editProof) = edited, case .committed(let editCommit) = editProof.outcome else {
                throw ResourceLiveFailure.presentation
            }
            #expect(editCommit.messageRevision == 2)
            #expect(try await mutations.recover(.init(identity: edit.identity, fingerprint: edit.fingerprint, action: .query)) == edited)
            let conversation = try ConversationStateCommand(operationID: .init(uuid: UUID()), roomID: room,
                isPinned: true, isArchived: false, muteUntil: nil, expectedRevision: .init(rawValue: 0)!,
                firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            let conversationProof = try await transport.setConversationState(command: conversation)
            guard case .committed(.conversationState(let state)) = conversationProof.outcome else { throw ResourceLiveFailure.presentation }
            #expect(state.isPinned && !state.isArchived)
            #expect(try await transport.setConversationState(command: conversation) == conversationProof)
            let muteUntil = Date().addingTimeInterval(600)
            let archived = try ConversationStateCommand(operationID: .init(uuid: UUID()), roomID: room,
                isPinned: false, isArchived: true, muteUntil: muteUntil, expectedRevision: state.revision,
                firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            let archivedProof = try await transport.setConversationState(command: archived)
            guard case .committed(.conversationState(let archivedState)) = archivedProof.outcome else { throw ResourceLiveFailure.presentation }
            #expect(!archivedState.isPinned && archivedState.isArchived && archivedState.muteUntil != nil)
            #expect(try await transport.setConversationState(command: archived) == archivedProof)

            let capabilities = try HTTPGroupCapabilityOperationClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
            let baseline = try await capabilities.pinBaseline(roomID: room, messageID: sent.messageID)
            let pinned = try await acceptCapability(capabilities, owner: author.userID, room: room,
                action: .pin(messageID: sent.messageID, isPinned: true, expectedRoomSequence: baseline.roomSequence))
            guard case .pinned(_, let isPinned, _) = pinned else { throw ResourceLiveFailure.presentation }
            #expect(isPinned)
            let history = try await viewerTransport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 100)
            #expect(history.events.contains { $0.roomSequence == editCommit.roomSequence })
            let editedPayloads = history.events.compactMap { try? IMRoomEventPayload(serializedBytes: $0.payload) }
            #expect(editedPayloads.contains { $0.eventType == "message.edited" && $0.messageEdited.text == "Acceptance edited" })
            let searchDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: searchDirectory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: searchDirectory) }
            let searchStore = try GRDBLocalSyncStore(databaseURL: searchDirectory.appendingPathComponent("search.sqlite"),
                installationBinding: .init(value: UUID()), userID: viewer.userID)
            _ = try await searchStore.applyGroupEventPage(history)
            try await searchStore.messageSearch.prepareMessageSearchIndex()
            while try await searchStore.messageSearch.processPendingMessageSearchIndexJobs() > 0 { try Task.checkCancellation() }
            #expect(try await searchStore.messageSearch.searchMessages(.init(query: "Acceptance edited", scope: .room(room))).hits.map(\.messageID) == [sent.messageID])
            #expect(try await searchStore.messageSearch.searchMessages(.init(query: "Acceptance original", scope: .room(room))).hits.isEmpty)
            let targetRoom = try await seedRoom(fixture, viewer: viewer.userID, author: author.userID)
            let forwarding = try HTTPForwardPlanOperationClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
            let forward = try ForwardPlanOperationCommand(actorUserID: author.userID,
                command: .init(operationID: .init(uuid: UUID()), sources: [.init(roomID: room, messageID: sent.messageID, revision: .init(2))],
                    targetRoomIDs: [targetRoom]), firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            var forwarded = try await forwarding.submit(forward)
            let forwardLimit = ContinuousClock.now + .seconds(45)
            while true {
                if case .receipt = forwarded { break }
                guard ContinuousClock.now < forwardLimit else { throw ResourceLiveFailure.processing }
                try await Task.sleep(for: .milliseconds(100))
                forwarded = try await forwarding.recover(forward, action: .query)
            }
            guard case .receipt(let resolved) = forwarded, resolved.validates(command: forward),
                  case .completed(let summary) = resolved.receipt.outcome else { throw ResourceLiveFailure.presentation }
            #expect(summary.succeededItemCount == 1 && summary.rejectedItemCount == 0)
            #expect(try await forwarding.recover(forward, action: .query) == forwarded)
            let copied = try await viewerTransport.pullGroupEvents(roomID: targetRoom, afterRoomSequence: 0, pageSize: 100)
            let copiedPayloads = copied.events.compactMap { try? IMRoomEventPayload(serializedBytes: $0.payload) }
            #expect(copiedPayloads.contains { $0.eventType == "message.accepted" && $0.messageAccepted.text == "Acceptance edited" })
            try await resourceWithdraw(fixture, account: author, roomID: room, messageID: sent.messageID, expectedMessageRevision: 2)
            let after = try await viewerTransport.pullGroupEvents(roomID: room, afterRoomSequence: history.nextRoomSequence, pageSize: 100)
            let withdrawalPayloads = after.events.compactMap { try? IMRoomEventPayload(serializedBytes: $0.payload) }
            #expect(withdrawalPayloads.contains { $0.eventType == "message.withdrawn" })
            _ = try await searchStore.applyGroupEventPage(after)
            while try await searchStore.messageSearch.processPendingMessageSearchIndexJobs() > 0 { try Task.checkCancellation() }
            #expect(try await searchStore.messageSearch.searchMessages(.init(query: "Acceptance edited", scope: .room(room))).hits.isEmpty)
            try await searchStore.close()
            print("Live acceptance: real TLS history to SQLite search; edit removes old text and withdrawal removes search hit.")
            await reader.disconnect(); await socket.disconnect()
        } catch { await reader.disconnect(); await socket.disconnect(); throw error }
        print("Live acceptance: TCP send idempotency/recovery, edit, conversation preference, pin, forward, history and withdrawal passed.")
    }

    @Test("real TCP acceptance waits for local projection before history GC and retains canonical content",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1"))
    func localRetentionAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let account = try await fixture.register().credentials
        let viewer = try await fixture.register().credentials
        let room = try await seedRoom(fixture, viewer: viewer.userID, author: account.userID)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binding = LocalInstallationBinding(value: UUID())
        let url = directory.appendingPathComponent("retention.sqlite")
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: account.userID)
        let intent = try SendIntent(id: UUID(), roomID: room, clientMessageID: .init(uuid: UUID()),
            text: "Retained canonical content", attachmentJobIDs: [])
        try await store.freezeMetadataSendIntent(intent)
        try await store.handOffSendIntent(intent.id)
        let work = try #require(try await store.dueOperationWork(now: Date(), kinds: [.sendMessage]).first)
        let command = try await store.messageSendCommand(workID: work.id)
        guard case .claimed = try await store.claimOperationWork(id: work.id, ownerID: UUID(), action: .submit, now: Date()) else {
            throw ResourceLiveFailure.presentation
        }
        let socket = try connection(authorSupplements: false)
        do {
            let session = try await authenticate(socket, account)
            let transport = ProtobufSyncTransport(wire: socket, protocolVersion: session.protocolVersion)
            let sender = ProtobufMessageSendOperationClient(transport: transport, connection: socket)
            guard case .receipt(let receipt) = try await sender.submit(command),
                  case .accepted(let accepted) = receipt.outcome else { throw ResourceLiveFailure.presentation }
            try await store.completeMessageSend(command, receipt: receipt)
            let later = Date().addingTimeInterval(8 * 86_400)
            #expect(try await store.pruneCompletedOperationHistory(now: later) == 0)
            #expect(try await store.submittedSendIntents(in: room).first?.status == .acceptedAwaitingProjection)
            let history = try await transport.pullGroupEvents(roomID: room, afterRoomSequence: 0, pageSize: 100)
            _ = try await store.applyGroupEventPage(history)
            #expect(try await store.messages(in: room).map(\.messageID) == [accepted.messageID])
            #expect(try await store.pruneCompletedOperationHistory(now: later) == 1)
            #expect(try await store.operationWork(id: work.id) == nil)
            #expect(try await store.messages(in: room).first?.text == intent.text)
            // Local history compaction must not erase the server's original outcome.
            #expect(try await sender.recover(.init(identity: command.identity, fingerprint: command.fingerprint,
                domainFingerprint: command.command.fingerprint)) == .receipt(receipt))
            try await store.close()
            let reopened = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: account.userID)
            #expect(try await reopened.messages(in: room).map(\.messageID) == [accepted.messageID])
            #expect(try await reopened.operationWork(id: work.id) == nil)
            try await reopened.close()
            await socket.disconnect()
        } catch {
            await socket.disconnect()
            try? await store.close()
            throw error
        }
        print("Live acceptance: real TCP send retained before projection; local GC removed history only after actual TLS projection and preserved canonical content and original server receipt across SQLite reopen.")
    }

    @Test("real group creation, announcement, permission, role and membership recovery",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1"))
    func groupOperationAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let owner = try await fixture.register().credentials
        let member = try await fixture.register().credentials
        let newcomer = try await fixture.register().credentials
        let http = URLSessionMediaEdgeHTTPTransport(session: fixture.http)
        let credentials = ResourceLiveCredentials(value: owner)
        let creation = try HTTPGroupCreationOperationClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
        let audience = try GroupCreationAudience.canonical([member.userID], actorUserID: owner.userID)
        let intent = try GroupCreationIntent(identity: .init(accountID: owner.userID, scope: .account(owner.userID),
            operation: .groupRoom(.init(uuid: UUID()))), title: "Functional acceptance", capacityClass: .standard,
            initialMemberCount: audience.count, audienceDigest: GroupCreationAudience.digest(audience),
            firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
        guard case .progress = try await creation.begin(intent),
              case .progress = try await creation.append(.init(intent: intent, offset: 0, memberUserIDs: audience)) else {
            throw ResourceLiveFailure.presentation
        }
        var result = try await creation.finalize(intent)
        let limit = ContinuousClock.now + .seconds(45)
        while case .progress = result {
            guard ContinuousClock.now < limit else { throw ResourceLiveFailure.processing }
            try await Task.sleep(for: .milliseconds(100))
            result = try await creation.recover(intent, action: .query)
        }
        guard case .receipt(let proof) = result, proof.validates(intent: intent),
              case .created(let room, _, _, _) = proof.outcome else { throw ResourceLiveFailure.presentation }
        #expect(try await creation.recover(intent, action: .query) == result)
        let socket = try connection(authorSupplements: false)
        do {
            let session = try await authenticate(socket, owner)
            let transport = ProtobufSyncTransport(wire: socket, protocolVersion: session.protocolVersion)
            let initial = try await transport.fetchRolePolicyBaseline(roomID: room)
            let capabilities = try HTTPGroupCapabilityOperationClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
            let announcement = try await acceptCapability(capabilities, owner: owner.userID, room: room,
                action: .announcement(body: "Acceptance announcement", expectedRevision: 0))
            guard case .announcement(let body, let revision, _) = announcement else { throw ResourceLiveFailure.presentation }
            #expect(body == "Acceptance announcement" && revision == 1)
            let permissions = initial.memberPermissions.symmetricDifference([.pinMessages])
            _ = try await acceptCapability(capabilities, owner: owner.userID, room: room,
                action: .rolePermissions(role: .member, permissions: permissions, expectedRevision: initial.permissionRevision))
            let changed = try await transport.fetchRolePolicyBaseline(roomID: room)
            #expect(changed.memberPermissions == permissions && changed.permissionRevision == initial.permissionRevision + 1)
            _ = try await acceptCapability(capabilities, owner: owner.userID, room: room,
                action: .memberRole(targetUserID: member.userID, role: .admin, expectedMembershipRevision: changed.membershipRevision))
            let roster = try await transport.listRoomMembers(roomID: room, cursor: nil, pageSize: 20)
            #expect(roster.members.contains { $0.userID == member.userID && $0.role == .admin })
            let membership = try HTTPMembershipOperationClient(baseURL: fixture.url(""), credentials: credentials, transport: http)
            for action in [RoomMembershipAction.add, .remove] {
                let before = try await transport.fetchRolePolicyBaseline(roomID: room)
                let change = try MembershipIntent(roomID: room, actorUserID: owner.userID, operationID: .init(uuid: UUID()),
                    targetUserID: newcomer.userID, action: action, expectedMembershipRevision: before.membershipRevision,
                    confirmedUntilMilliseconds: liveAcceptanceDeadline())
                guard case .admitted(let admission) = try await membership.admit(change) else { throw ResourceLiveFailure.presentation }
                let command = try MembershipOperationCommand(intent: change, admission: admission)
                let applied = try await membership.submit(command)
                guard case .receipt(let receipt) = applied, receipt.validates(command: command), case .changed = receipt.outcome else {
                    throw ResourceLiveFailure.presentation
                }
                #expect(try await membership.recover(command, action: .query) == applied)
                let current = try await transport.listRoomMembers(roomID: room, cursor: nil, pageSize: 20)
                #expect(current.members.contains { $0.userID == newcomer.userID } == (action == .add))
            }
            await socket.disconnect()
        } catch { await socket.disconnect(); throw error }
        print("Live acceptance: group creation, announcement, permissions, role, membership add/remove and original recovery passed.")
    }

    private func acceptCapability(_ client: HTTPGroupCapabilityOperationClient, owner: UserID, room: RoomID,
                                  action: GroupCapabilityAction) async throws -> GroupCapabilityValue {
        let reference: OperationReference
        let scope: OperationScope
        switch action {
        case .pin(let message, _, _): reference = .pinnedMessage(.init(uuid: UUID())); scope = .message(room, message)
        case .announcement: reference = .groupAnnouncement(.init(uuid: UUID())); scope = .room(room)
        case .rolePermissions: reference = .groupPermission(.init(uuid: UUID())); scope = .room(room)
        case .memberRole: reference = .groupRole(.init(uuid: UUID())); scope = .room(room)
        case .transferOwnership: reference = .groupOwnership(.init(uuid: UUID())); scope = .room(room)
        case .dissolve: reference = .groupDissolution(.init(uuid: UUID())); scope = .room(room)
        }
        let intent = try GroupCapabilityIntent(identity: .init(accountID: owner, scope: scope, operation: reference),
            action: action, confirmedUntilMilliseconds: liveAcceptanceDeadline())
        guard case .admitted(let admission) = try await client.admit(intent) else { throw ResourceLiveFailure.presentation }
        let command = try GroupCapabilityCommand(intent: intent, admission: admission)
        let result = try await client.submit(command)
        guard case .receipt(let receipt) = result, receipt.validates(command: command),
              case .applied(let value) = receipt.outcome else { throw ResourceLiveFailure.presentation }
        #expect(try await client.recover(command, action: .query) == result)
        return value
    }

    @Test("real account preferences persist and recover their original outcomes",
          arguments: [OperationKind.strangerMessagePreference, .userAddPreference, .readReceiptPreference, .liveActivityPreference])
    func accountPreferenceAcceptance(kind: OperationKind) async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let account = try await fixture.register().credentials
        let client = try HTTPAccountPreferenceOperationClient(baseURL: fixture.url(""),
            credentials: ResourceLiveCredentials(value: account), transport: URLSessionMediaEdgeHTTPTransport(session: fixture.http))
        let initial = try await client.baseline(kind: kind)
        let reference: OperationReference
        let values: [AccountPreferenceValue]
        switch kind {
        case .strangerMessagePreference:
            reference = .strangerMessagePreference(.init(uuid: UUID()))
            values = [.strangerMessage(.deny), .strangerMessage(.allow)]
        case .userAddPreference:
            reference = .userAddPreference(.init(uuid: UUID()))
            values = [.userAdd(.deny), .userAdd(.allow)]
        case .readReceiptPreference:
            reference = .readReceiptPreference(.init(uuid: UUID()))
            values = [.readReceipt(allowsDirectReadReceipts: false, allowsGroupReadReceipts: false),
                      .readReceipt(allowsDirectReadReceipts: true, allowsGroupReadReceipts: true)]
        case .liveActivityPreference:
            reference = .liveActivityPreference(.init(uuid: UUID()))
            values = [.liveActivity(allowsOnlinePresence: false, allowsTypingIndicators: false),
                      .liveActivity(allowsOnlinePresence: true, allowsTypingIndicators: true)]
        default: throw ResourceLiveFailure.presentation
        }
        let value = try #require(values.first { $0 != initial.value })
        let command = try AccountPreferenceCommand(identity: .init(accountID: account.userID,
            scope: .account(account.userID), operation: reference), value: value,
            expectedRevision: initial.revision, firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
        let submitted = try await client.submit(command)
        guard case .receipt(let receipt) = submitted, case .applied = receipt.outcome else {
            Issue.record("Preference change was not applied: \(kind.rawValue)"); return
        }
        #expect(receipt.validates(command: command))
        #expect(try await client.recover(command, action: .query) == submitted)
        #expect(try await client.submit(command) == submitted)
        let persisted = try await client.baseline(kind: kind)
        #expect(persisted.ownerUserID == account.userID && persisted.value == value)
        #expect(persisted.revision == initial.revision + 1)
        print("Live acceptance: \(kind.rawValue) submit/replay/recover/persisted read passed.")
    }

    @Test("real relationship removal, block reversal and contact alias recovery")
    func socialAndAliasAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let owner = try await fixture.register().credentials
        let peer = try await fixture.register().credentials
        let client = try HTTPSocialOperationClient(baseURL: fixture.url(""), credentials: ResourceLiveCredentials(value: owner),
            transport: URLSessionMediaEdgeHTTPTransport(session: fixture.http))
        try await resourceRelationship(fixture, account: owner, target: peer.userID, action: .request)
        try await resourceRelationship(fixture, account: peer, target: owner.userID, action: .accept)
        let accepted = try await client.baseline(targetUserID: peer.userID)
        #expect(accepted.relationshipState == .accepted)
        let names = try HTTPNameOperationClient(endpoint: fixture.url("api/profile-presentations"), credentials: ResourceLiveCredentials(value: owner),
            transport: URLSessionPushEndpointHTTPTransport(session: fixture.http))
        var baseline = try await names.contactSnapshot(owner: owner.userID, target: peer.userID)
        for name: String? in ["Acceptance contact", nil] {
            let command = try ContactAliasUpdateCommand(ownerUserID: owner.userID, targetUserID: peer.userID,
                operationID: .init(uuid: UUID()), expectedRevision: baseline.value?.revision, remarkName: name,
                firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            let receipt = try await names.submit(command)
            guard case .committed(let saved) = receipt.outcome else { Issue.record("Alias change was not committed"); return }
            #expect(receipt.validates(command) && saved.remarkName == name)
            #expect(try await names.recover(.init(identity: command.identity, fingerprint: command.fingerprint, action: .query)) == .receipt(receipt))
            baseline = try await names.contactSnapshot(owner: owner.userID, target: peer.userID)
            #expect(baseline.value == saved)
        }
        try await resourceRelationship(fixture, account: owner, target: peer.userID, action: .remove)
        #expect(try await client.baseline(targetUserID: peer.userID).relationshipState == .none)
        for action in [UserBlockAction.block, .unblock] {
            let before = try await client.baseline(targetUserID: peer.userID)
            let command = try SocialOperationCommand(identity: .init(accountID: owner.userID,
                scope: .userPair(owner.userID, peer.userID), operation: .userBlock(.init(uuid: UUID()))),
                action: .userBlock(action), expectedRevision: before.blockRevision,
                firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            let result = try await client.submit(command)
            guard case .receipt(let receipt) = result,
                  case .applied(.userBlock(let blocked, _)) = receipt.outcome else { Issue.record("Block change was not applied"); return }
            #expect(blocked == (action == .block) && receipt.validates(command: command))
            #expect(try await client.recover(command, action: .query) == result)
            #expect(try await client.baseline(targetUserID: peer.userID).isBlocked == blocked)
        }
        print("Live acceptance: relationship request/accept/remove, contact alias set/clear/recover, block/unblock persisted reads passed.")
    }
}

private func liveAcceptanceDeadline() -> UInt64 {
    UInt64(Date().timeIntervalSince1970 * 1_000) + 120_000
}
extension LiveResourceAuthorTests {
    @Test("real direct-room uniqueness, online presence and typing delivery",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1"))
    func liveActivityAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let author = try await fixture.register().credentials
        let viewer = try await fixture.register().credentials
        _ = try await resourceRelationship(fixture, account: author, target: viewer.userID, action: .request)
        _ = try await resourceRelationship(fixture, account: viewer, target: author.userID, action: .accept)
        // Both new operations race before either side has a room projection.
        async let authorOpening = resourceOpenDirect(fixture, account: author, target: viewer.userID)
        async let viewerOpening = resourceOpenDirect(fixture, account: viewer, target: author.userID)
        let (first, repeated) = try await (authorOpening, viewerOpening)
        #expect(first.roomID == repeated.roomID)
        #expect(try await resourceOpenDirect(fixture, account: author, target: viewer.userID).roomID == first.roomID)
        for account in [author, viewer] {
            let preferences = try HTTPAccountPreferenceOperationClient(baseURL: fixture.url(""),
                credentials: ResourceLiveCredentials(value: account), transport: URLSessionMediaEdgeHTTPTransport(session: fixture.http))
            let baseline = try await preferences.baseline(kind: .liveActivityPreference)
            let command = try AccountPreferenceCommand(identity: .init(accountID: account.userID,
                scope: .account(account.userID), operation: .liveActivityPreference(.init(uuid: UUID()))),
                value: .liveActivity(allowsOnlinePresence: true, allowsTypingIndicators: true),
                expectedRevision: baseline.revision, firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
            guard case .receipt(let proof) = try await preferences.submit(command), case .applied = proof.outcome else {
                throw ResourceLiveFailure.presentation
            }
        }
        let authorSocket = try connection(authorSupplements: false)
        let viewerSocket = try connection(authorSupplements: false)
        do {
            let authorSession = try await authenticate(authorSocket, author)
            let viewerSession = try await authenticate(viewerSocket, viewer)
            let authorTransport = ProtobufSyncTransport(wire: authorSocket, protocolVersion: authorSession.protocolVersion)
            let viewerTransport = ProtobufSyncTransport(wire: viewerSocket, protocolVersion: viewerSession.protocolVersion)
            try await authorTransport.setPresencePublicationMode(.allowWhenAuthorized)
            let presence = try await viewerTransport.subscribePresence(roomID: first.roomID)
            #expect(presence.roomID == first.roomID && presence.targetUserID == author.userID && presence.isOnline)
            #expect(presence.expiresAt > Date())
            print("Live acceptance stage: direct-room uniqueness and online presence verified.")
            try await viewerTransport.subscribeTyping(roomID: first.roomID)
            // Publish immediately after the ACK. Ephemeral typing must not
            // depend on the client waiting for a later coverage notification.
            let coverage = await viewerSocket.realtimeCoverageChanges()
            for isTyping in [true, false] {
                try await authorTransport.setTyping(roomID: first.roomID, isTyping: isTyping)
                print("Live acceptance stage: awaiting typing state \(isTyping).")
                let event = try await bounded {
                    while true {
                        if case .typing(let state) = try await viewerSocket.nextLiveActivityEvent(),
                           state.roomID == first.roomID, state.userID == author.userID, state.isTyping == isTyping { return state }
                    }
                }
                if isTyping { #expect(event.expiresAt > Date()) }
                print("Live acceptance stage: received typing state \(isTyping).")
            }
            _ = try await bounded {
                for await state in coverage {
                    if state.scope == .typing, state.scopeID.lowercased() == first.roomID.rawValue.lowercased(), state.subscriptionInstalled { return state }
                }
                throw ResourceLiveFailure.timeout
            }
            print("Live acceptance stage: typing coverage verified after immediate start/stop delivery.")
            try await viewerTransport.unsubscribeTyping(roomID: first.roomID)
            try await viewerTransport.unsubscribePresence(roomID: first.roomID)
            await authorSocket.disconnect(); await viewerSocket.disconnect()
        } catch { await authorSocket.disconnect(); await viewerSocket.disconnect(); throw error }
        print("Live acceptance: both directions open the same direct room; authorized presence and typing start/stop delivered on real TLS.")
    }
}
extension LiveResourceAuthorTests {
    @Test("real stranger policy updates affect an already warm private-room sender",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1"))
    func strangerPolicyAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let author = try await fixture.register().credentials
        let viewer = try await fixture.register().credentials
        // No friend request/acceptance is performed for these two accounts.
        let room = try await resourceOpenDirect(fixture, account: author, target: viewer.userID).roomID
        let socket = try connection(authorSupplements: false)
        do {
            let session = try await authenticate(socket, author)
            let transport = ProtobufSyncTransport(wire: socket, protocolVersion: session.protocolVersion)
            let sender = ProtobufMessageSendOperationClient(transport: transport, connection: socket)
            _ = try await resourceSend(fixture, client: sender, account: author, roomID: room,
                clientMessageID: .init(uuid: UUID()), text: "Warm stranger scope", media: [], mentions: [])
            let policy = try HTTPAccountPreferenceOperationClient(baseURL: fixture.url(""),
                credentials: ResourceLiveCredentials(value: viewer), transport: URLSessionMediaEdgeHTTPTransport(session: fixture.http))
            for allows in [false, true] {
                let baseline = try await policy.baseline(kind: .strangerMessagePreference)
                let change = try AccountPreferenceCommand(identity: .init(accountID: viewer.userID,
                    scope: .account(viewer.userID), operation: .strangerMessagePreference(.init(uuid: UUID()))),
                    value: .strangerMessage(allows ? .allow : .deny), expectedRevision: baseline.revision,
                    firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
                guard case .receipt(let updated) = try await policy.submit(change),
                      updated.validates(command: change), case .applied = updated.outcome else {
                    throw ResourceLiveFailure.presentation
                }
                let command = try MessageSendOperationCommand(command: .init(roomID: room,
                    senderUserID: author.userID, clientMessageID: .init(uuid: UUID()),
                    text: "Send after stranger policy change", limits: .init(maxUTF8Bytes: 4096)),
                    firstSubmissionDeadlineMilliseconds: liveAcceptanceDeadline())
                guard case .receipt(let result) = try await sender.submit(command),
                      try result.validates(identity: command.identity, fingerprint: command.fingerprint) else {
                    throw ResourceLiveFailure.presentation
                }
                switch result.outcome {
                case .accepted: #expect(allows)
                case .rejected(let reason):
                    #expect(!allows)
                    #expect(reason == .directPolicyDenied)
                }
            }
            await socket.disconnect()
        } catch { await socket.disconnect(); throw error }
        print("Live acceptance: warm stranger scope denied after policy change and accepted after reversal on the same TLS connection.")
    }

    @Test("real operator account disable ends HTTP sessions and rejects login and TLS authentication",
          .enabled(if: ProcessInfo.processInfo.environment["IM_LIVE_EXTENDED_ACCEPTANCE"] == "1"))
    func accountDisableAcceptance() async throws {
        let fixture = try LiveAccountFixture()
        defer { fixture.close() }
        let account = try await fixture.register()
        let store = LiveAccountCredentialStore(account.credentials)
        let session = try fixture.session(store)
        _ = try await session.restoreState()
        let devices = try await fixture.devices(session)
        #expect(try await devices.list(cursor: nil, pageSize: 10).sessions.count == 1)
        let socket = try connection(authorSupplements: false)
        _ = try await authenticate(socket, account.credentials)
        var request = URLRequest(url: fixture.url("__fixture__/disable-account"))
        request.httpMethod = "POST"
        request.setValue(try #require(ProcessInfo.processInfo.environment["IM_LIVE_RESOURCE_FIXTURE_TOKEN"]), forHTTPHeaderField: "X-Resource-Fixture")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["operationID": UUID().uuidString,
            "userID": account.credentials.userID.rawValue, "reason": "policy_enforcement"])
        var disabledAt: Int64?
        for expected in ["disabled", "idempotent"] {
            let (data, response) = try await fixture.http.data(for: request)
            try #require((response as? HTTPURLResponse)?.statusCode == 200)
            let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(result["outcome"] as? String == expected)
            let timestamp = try #require(result["disabledAtMilliseconds"] as? Int64)
            if let disabledAt { #expect(timestamp == disabledAt) } else { disabledAt = timestamp }
        }
        // No local disconnect or HTTP session teardown may manufacture this
        // observation: the already authenticated physical socket must end.
        _ = try await bounded {
            while await socket.authenticatedConnectionID() != nil {
                try await Task.sleep(for: .milliseconds(100))
            }
            return true
        }
        print("Live acceptance: pre-existing authenticated TLS connection ended after Operator disable.")
        await #expect(throws: (any Error).self) { try await devices.list(cursor: nil, pageSize: 10) }
        #expect(await session.currentState() == .unauthenticated)
        #expect(await store.load() == nil)
        await #expect(throws: (any Error).self) { try await fixture.login(account.handle) }
        await #expect(throws: (any Error).self) { try await authenticate(socket, account.credentials) }
        await socket.disconnect()
        print("Live acceptance: actual Operator disable/replay, HTTP session termination, credential removal and login/TLS rejection passed.")
    }
}
#endif
