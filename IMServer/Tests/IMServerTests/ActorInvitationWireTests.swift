@testable import IMServerApplication
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("actor invitation wire")
struct ActorInvitationWireTests {
    private let actor = try! UserID("actor-a")
    private let roomID = try! RoomID("room-b")
    private let inviteID = try! GroupInviteID("invite-c")
    private let requestID = try! GroupJoinRequestID("request-d")
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let secret = try! GroupInviteSecret(String(repeating: "a", count: 43))

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test func completePublicValuesAndOutcomes() throws {
        let link = try GroupInviteLink(inviteID: inviteID, roomID: roomID, roomTitle: "Team", secret: secret,
                                         state: .active, expiresAt: now.addingTimeInterval(3600),
                                         maximumApprovedUses: 8, approvedUseCount: 3, createdAt: now)
        #expect(try roundTrip(ActorGroupInviteLinkWire(domain: link)).toDomain() == link)
        let handle = try PublicHandle("alice_1")
        let applicant = try PublicIdentity(userID: actor, handle: handle, displayName: "Alice", accountKind: .regular)
        let request = try GroupJoinRequest(requestID: requestID, inviteID: inviteID, roomID: roomID,
                                             applicant: applicant, note: "Hello", state: .approving,
                                             resumableDecisionOperationID: try GroupJoinDecisionOperationID("decision-e"),
                                             createdAt: now, decidedAt: nil)
        let wire = ActorGroupJoinRequestWire(domain: request)
        #expect(try roundTrip(wire).toDomain() == request)
        let result = ActorGroupJoinDecisionOutcomeWire(domain: .alreadyDecided(request))
        #expect(try roundTrip(result).toDomain() == .alreadyDecided(request))
        let previewRecord = GroupInvitePreviewRecord(inviteID: inviteID, roomID: roomID,
            roomTitle: "Team", expiresAt: now.addingTimeInterval(3600), requestState: .pending,
            requestID: requestID, isAlreadyMember: false)
        let preview = ActorGroupInvitePreviewPersistenceOutcomeWire(domain: .available(previewRecord))
        #expect(try roundTrip(preview).toDomain() == .available(previewRecord))
        #expect(try roundTrip(ActorGroupInvitePreviewPersistenceOutcomeWire.unavailable).toDomain() == .unavailable)
        let page = GroupJoinRequestPage(requests: [request], nextCursor: "next-page")
        #expect(try roundTrip(ActorGroupJoinRequestPageWire(domain: page)).toDomain() == page)
    }

    @Test func confidentialInputsAndReplay() throws {
        let secretWire = ActorInviteSecretWire(domain: secret)
        #expect(secretWire.description == "<redacted-group-invite-secret>")
        #expect(try roundTrip(secretWire).toDomain() == secret)
        let digest = ActorInviteTokenDigestWire(bytes: Data(repeating: 1, count: 32))
        #expect(try roundTrip(digest).validatedBytes() == digest.bytes)
        #expect(throws: GroupInvitationServiceError.invalidRequest) {
            try ActorPendingGroupJoinsQueryWire(roomID: roomID, reviewerUserID: actor,
                                                  cursor: "bad-cursor", pageSize: 10).validatedPageSize()
        }

        #expect(throws: GroupInvitationServiceError.invalidRequest) {
            try ActorInviteTokenDigestWire(bytes: Data()).validatedBytes()
        }
        #expect(throws: GroupInvitationValidationError.invalidSecret) {
            try ActorInviteSecretWire(rawValue: "short").toDomain()
        }
    }

    @Test func seededPersistenceAndInvalidWire() throws {
        let seed = GroupInviteCreatePersistenceRequest(inviteID: inviteID, roomID: roomID, actorUserID: actor,
            operationID: try GroupInviteOperationID("invite-op"), tokenDigest: Data(repeating: 2, count: 32),
            requestedLifetimeSeconds: 3600, expiresAt: now.addingTimeInterval(3600),
            maximumApprovedUses: 8, maximumActiveInvitesPerRoom: 12, createdAt: now)
        let mirrored = try roundTrip(ActorInviteCreatePersistenceWire(domain: seed)).toDomain()
        #expect(mirrored.inviteID == seed.inviteID)
        #expect(mirrored.tokenDigest == seed.tokenDigest)
        #expect(mirrored.expiresAt == seed.expiresAt)
        #expect(mirrored.maximumActiveInvitesPerRoom == seed.maximumActiveInvitesPerRoom)
        #expect(throws: PublicIdentityValidationError.invalidHandle) {
            try ActorInvitationPublicIdentityWire(userID: actor, handle: "@Alice", displayName: "Alice", accountKind: .regular).toDomain()
        }
        #expect(throws: GroupInvitationValidationError.invalidPreview) {
            try ActorGroupInvitePreviewWire(inviteID: inviteID, roomID: roomID, roomTitle: "Team",
                expiresAt: now, requestState: .pending, requestID: nil, isAlreadyMember: false).toDomain()
        }
    }
    @Test func reservedQuotaIntentAndExactTimestamp() throws {
        let intent = GroupJoinQuotaIntent(
            applicantUserID: UUID(), operationID: UUID(), requestID: UUID(), roomID: UUID(), inviteID: UUID(),
            tokenDigest: Data(repeating: 7, count: 32), note: "Needs access", maximumPendingPerInvite: 10,
            generation: 2, phase: .held, outcome: nil, targetRequestID: nil,
            createdAt: now, attemptCreatedAt: now, updatedAt: now, nextCheckAt: now,
            leaseToken: UUID(), leaseUntil: now.addingTimeInterval(30), attemptCount: 1)
        let wire = ActorGroupJoinQuotaIntentWire(domain: intent)
        #expect(try roundTrip(wire).toDomain() == intent)
        #expect(RoomInvitationQuery.reservedObservation(wire).retryPolicy == .readOnly)
        let bad = ActorGroupJoinQuotaIntentWire(
            applicantUserID: wire.applicantUserID, operationID: wire.operationID, requestID: wire.requestID,
            roomID: wire.roomID, inviteID: wire.inviteID, tokenDigest: .init(bytes: Data()), note: wire.note,
            maximumPendingPerInvite: wire.maximumPendingPerInvite, generation: wire.generation,
            phase: wire.phase, outcome: wire.outcome, targetRequestID: wire.targetRequestID,
            createdAt: wire.createdAt, attemptCreatedAt: wire.attemptCreatedAt, updatedAt: wire.updatedAt,
            nextCheckAt: wire.nextCheckAt, leaseToken: wire.leaseToken, leaseUntil: wire.leaseUntil,
            attemptCount: wire.attemptCount)
        #expect(throws: GroupInvitationServiceError.invalidRequest) { try bad.toDomain() }
        // A retried operation whose request already ended is replayed with its
        // persisted terminal (or denied) intent; the wire must round-trip it.
        func settled(_ phase: GroupJoinQuotaPhase, _ outcome: GroupJoinQuotaOutcome?, target: UUID?) -> GroupJoinQuotaIntent {
            .init(applicantUserID: intent.applicantUserID, operationID: intent.operationID, requestID: intent.requestID,
                  roomID: intent.roomID, inviteID: intent.inviteID, tokenDigest: intent.tokenDigest, note: intent.note,
                  maximumPendingPerInvite: 10, generation: 2, phase: phase, outcome: outcome, targetRequestID: target,
                  createdAt: now, attemptCreatedAt: now, updatedAt: now, nextCheckAt: now,
                  leaseToken: nil, leaseUntil: nil, attemptCount: 1)
        }
        let target = UUID()
        for valid in [settled(.tracking, .pending, target: target), settled(.terminal, .cancelled, target: target),
                      settled(.terminal, .approved, target: target), settled(.terminal, .rejected, target: target),
                      settled(.terminal, .alreadyMember, target: nil), settled(.denied, .rateLimited, target: nil)] {
            #expect(try roundTrip(ActorGroupJoinQuotaIntentWire(domain: valid)).toDomain() == valid)
        }
        for invalid in [settled(.terminal, .pending, target: target), settled(.terminal, .cancelled, target: nil),
                        settled(.tracking, .pending, target: nil), settled(.denied, .approved, target: nil),
                        settled(.held, .cancelled, target: nil)] {
            #expect(throws: GroupInvitationServiceError.invalidRequest) {
                try ActorGroupJoinQuotaIntentWire(domain: invalid).toDomain()
            }
        }
        let seed = GroupInviteCreatePersistenceRequest(inviteID: inviteID, roomID: roomID, actorUserID: actor,
            operationID: try GroupInviteOperationID("invite-op"), tokenDigest: Data(repeating: 2, count: 32),
            requestedLifetimeSeconds: 3600, expiresAt: now.addingTimeInterval(3600),
            maximumApprovedUses: 8, maximumActiveInvitesPerRoom: 12, createdAt: now)
        let seedWire = ActorInviteCreatePersistenceWire(domain: seed)
        #expect(try roundTrip(seedWire).toDomain().persistedTimestamps == seed.persistedTimestamps)
        // Every instant PostgreSQL stores must cross the wire, including ones
        // far from 1970 where a Date step is coarser than a microsecond.
        for instant in [1_750_000_000, 946_684_800 + 0.00000125, 946_684_800 - 0.00000125, 1_750_000_000.1234567,
                        -210_866_803_200 + 10.223, 9_224_318_016_000 - 1000.223] {
            let base = Date(timeIntervalSince1970: instant)
            let request = GroupInviteCreatePersistenceRequest(inviteID: inviteID, roomID: roomID, actorUserID: actor,
                operationID: try GroupInviteOperationID("invite-op"), tokenDigest: Data(repeating: 2, count: 32),
                requestedLifetimeSeconds: 300, expiresAt: base.addingTimeInterval(300),
                maximumApprovedUses: 8, maximumActiveInvitesPerRoom: 12, createdAt: base)
            let decoded = try roundTrip(ActorInviteCreatePersistenceWire(domain: request)).toDomain()
            #expect(decoded.persistedTimestamps == request.persistedTimestamps)
        }
    }

}
