@testable import IMServerApplication
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("Actor administration typed wire")
struct ActorAdministrationWireTests {
    private let room = try! RoomID("room-a")
    private let actor = try! UserID("actor-a")
    private let target = try! UserID("target-b")
    private let message = try! MessageID("message-c")
    private let event = try! EventID("event-d")
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        return try decoder.decode(T.self, from: encoder.encode(value))
    }

    @Test("every command and query preserves its business identity and fields")
    func commandsAndQueries() throws {
        let reason = try ModerationReasonCode("review_1")
        let trusted = ActorTrustedSafetyWire(try TrustedSafetyModeration(
            roomID: room, operationID: ModerationOperationID("trusted-op"), action: .redactMessage,
            messageID: message, expectedMessageRevision: 7, reasonCode: reason))
        #expect(try trusted.trustedModeration().expectedMessageRevision == 7)
        let control = ActorTrustedSafetyWire(try TrustedSafetyRoomControl(
            roomID: room, operationID: ModerationOperationID("freeze-op"),
            action: .freezeRoom, reasonCode: reason))
        #expect(try control.trustedRoomControl().action == .freezeRoom)
        let nickname = ActorGroupNicknameUpdateWire(command: try .init(actorUserID: actor, roomID: room,
            operationID: .init("nickname-op"), expectedRevision: .init(rawValue: 8), nickname: "Name", firstSubmissionDeadlineMilliseconds: 1_700_000_120_000))
        let commands: [RoomAdministrationCommand] = [.trustedSafety(trusted), .trustedSafety(control), .groupNickname(nickname)]
        for command in commands {
            #expect(try roundTrip(command) == command)
            #expect(command.roomID == room)
            #expect(command.retryPolicy == .durableIdempotent)
            if case .trustedSafety = command { #expect(command.actorUserID == nil) }
            else { #expect(command.actorUserID == actor) }
        }
        #expect(commands[2].stableOperationIdentity == .groupNickname(nickname.operationID))

        let query = RoomAdministrationQuery.groupNicknames(
            .init(roomID: room, actorUserID: actor, afterUserID: target, limit: 100))
        #expect(try roundTrip(query) == query)
        #expect(query.roomID == room && query.actorUserID == actor && query.retryPolicy == .readOnly)
        if case .groupNicknames(let value) = query { try value.validateForDomain() }
    }

    @Test("all result families retain revisions, sequences, events, times and outcome cases")
    func results() throws {
        let change = try RoomMembershipChange(roomID: room, targetUserID: target,
            action: .remove, membershipRevision: 9, roomSequence: 10, eventID: event, createdAt: now)
        let membership = ActorMembershipOutcomeWire(RoomMembershipChangeOutcome.changed(change))
        #expect(try membership.domain() == .changed(change))
        #expect(try roundTrip(membership) == membership)
        #expect(try ActorMembershipOutcomeWire(RoomMembershipChangeOutcome.revisionConflict(current: 12)).domain()
            == .revisionConflict(current: 12))

        let pinnedValue = try PinnedMessage(roomID: room, messageID: message,
            isPinned: true, roomSequence: 11, updatedAt: now)
        let pinned = ActorGroupCapabilityOutcomeWire<ActorPinnedMessageResultWire>(
            GroupCapabilitiesOutcome<PinnedMessage>.idempotent(pinnedValue))
        #expect(try pinned.domain() == .idempotent(pinnedValue))
        let announcementValue = try GroupAnnouncement(roomID: room, body: "announcement",
            revision: 12, roomSequence: 13, updatedAt: now)
        let announcement = ActorGroupCapabilityOutcomeWire<ActorGroupAnnouncementResultWire>(
            GroupCapabilitiesOutcome<GroupAnnouncement>.applied(announcementValue))
        #expect(try announcement.domain() == .applied(announcementValue))
        let permissionValue = try GroupRolePermissionsChange(roomID: room, role: .member,
            permissions: [.sendMessages, .pinMessages], revision: 14, roomSequence: 15)
        let permission = ActorGroupCapabilityOutcomeWire<ActorRolePermissionsResultWire>(
            GroupCapabilitiesOutcome<GroupRolePermissionsChange>.applied(permissionValue))
        #expect(try permission.domain() == .applied(permissionValue))
        let memberValue = try GroupMemberRoleChange(roomID: room, targetUserID: target,
            role: .admin, membershipRevision: 16, roomSequence: 17)
        let memberRole = ActorGroupCapabilityOutcomeWire<ActorMemberRoleResultWire>(
            GroupCapabilitiesOutcome<GroupMemberRoleChange>.idempotent(memberValue))
        #expect(try memberRole.domain() == .idempotent(memberValue))

        let moderationValue = try ModerationResult(roomID: room,
            operationID: ModerationOperationID("moderation-result"), action: .removeMember,
            targetUserID: target, messageID: nil, messageRevision: nil,
            membershipRevision: 18, muteUntil: nil, roomSequence: 19, eventID: event, createdAt: now)
        let moderation = ActorModerationOutcomeWire(ModerationOutcome.applied(moderationValue))
        #expect(try moderation.domain() == .applied(moderationValue))
        let presentation = try GroupMemberPresentation(roomID: room, userID: target,
            groupNickname: "Member", revision: ProfileRevision(rawValue: 20)!)
        let page = ActorGroupNicknamePageWire(GroupNicknamePage(values: [presentation], nextCursor: target))
        #expect(try page.domain() == GroupNicknamePage(values: [presentation], nextCursor: target))

        let results: [RoomAdministrationResult] = [
            .membership(membership), .pinned(pinned), .announcement(announcement),
            .rolePermissions(permission), .memberRole(memberRole),
            .trustedSafety(moderation), .groupNickname(try .init(
                identity: GroupNicknameUpdateCommand(actorUserID: target, roomID: room,
                    operationID: GroupNicknameOperationID("result-nickname"), expectedRevision: nil,
                    nickname: "Member", firstSubmissionDeadlineMilliseconds: 1000).identity,
                fingerprint: GroupNicknameUpdateCommand(actorUserID: target, roomID: room,
                    operationID: GroupNicknameOperationID("result-nickname"), expectedRevision: nil,
                    nickname: "Member", firstSubmissionDeadlineMilliseconds: 1000).fingerprint,
                outcome: .committed(presentation), resolvedAtMilliseconds: 1)), .groupNicknames(page)
        ]
        for result in results { #expect(try roundTrip(result) == result) }
        let failureCases: [RoomAdministrationResult] = [
            .membership(.rateLimited(retryAfterSeconds: 5)),
            .membership(.unavailable(.expiredShardLease)),
            .pinned(.alreadyInDesiredState), .announcement(.revisionConflict),
            .rolePermissions(.idempotencyConflict), .memberRole(.unavailable(.missingShardLease)),
            .trustedSafety(.messageAlreadyRedacted)
        ]
        for result in failureCases { #expect(try roundTrip(result) == result) }

        let membershipFailures: [ActorMembershipOutcomeWire] = [
            .idempotent(.init(change)), .idempotencyConflict, .revisionConflict(current: 0),
            .targetAlreadyMember, .targetNotMember, .memberLimitReached,
            .rateLimited(retryAfterSeconds: 5), .unavailable(.missingShardLease)
        ]
        for value in membershipFailures {
            #expect(try roundTrip(value) == value)
            #expect(ActorMembershipOutcomeWire(try value.domain()) == value)
        }
        let capabilityFailures: [ActorGroupCapabilityOutcomeWire<ActorPinnedMessageResultWire>] = [
            .applied(.init(pinnedValue)), .idempotent(.init(pinnedValue)), .idempotencyConflict,
            .alreadyInDesiredState, .revisionConflict, .rateLimited(retryAfterSeconds: 3),
            .unavailable(.expiredShardLease)
        ]
        for value in capabilityFailures {
            #expect(try roundTrip(value) == value)
            #expect(ActorGroupCapabilityOutcomeWire<ActorPinnedMessageResultWire>(try value.domain()) == value)
        }
        let moderationFailures: [ActorModerationOutcomeWire] = [
            .applied(.init(moderationValue)), .idempotent(.init(moderationValue)),
            .idempotencyConflict, .targetNotMember, .messageAlreadyRedacted,
            .actionAlreadyInDesiredState, .rateLimited(retryAfterSeconds: 7),
            .unavailable(.missingShardLease)
        ]
        for value in moderationFailures {
            #expect(try roundTrip(value) == value)
            #expect(ActorModerationOutcomeWire(try value.domain()) == value)
        }
    }

    @Test("malformed wire fails decoding or throwing domain mapping")
    func invalidWire() throws {
        let trusted = ActorTrustedSafetyWire(roomID: room,
            operationID: try ModerationOperationID("bad-trusted"), action: .redactMessage,
            messageID: message, expectedMessageRevision: UInt64.max, reasonCode: "safety")
        #expect(throws: (any Error).self) { try trusted.trustedModeration() }
        #expect(throws: (any Error).self) {
            try GroupNicknameUpdateCommand(actorUserID: actor, roomID: room,
                operationID: GroupNicknameOperationID("bad-nickname"), expectedRevision: nil,
                nickname: String(repeating: "x", count: 81), firstSubmissionDeadlineMilliseconds: 1000)
        }
        let invalidPresentation = ActorGroupMemberPresentationWire(roomID: room, userID: target,
            groupNickname: "\u{0001}", revision: ProfileRevision(rawValue: 1)!)
        #expect(throws: (any Error).self) { try invalidPresentation.domain() }
        let noncanonicalPresentation = ActorGroupMemberPresentationWire(roomID: room, userID: target,
            groupNickname: " Name ", revision: ProfileRevision(rawValue: 1)!)
        #expect(throws: ProfilePresentationValidationError.invalidDisplayName) {
            try noncanonicalPresentation.domain()
        }
        let invalidResult = ActorMembershipChangeResultWire(roomID: room, targetUserID: target,
            action: .add, membershipRevision: 0, roomSequence: 1, eventID: event, createdAt: now)
        #expect(throws: (any Error).self) { try invalidResult.domain() }
        let invalidDate = ActorPinnedMessageResultWire(roomID: room, messageID: message,
            isPinned: true, roomSequence: 1, updatedAt: .distantFuture.addingTimeInterval(.infinity))
        #expect(throws: ActorAdministrationWireError.invalidDate) { try invalidDate.domain() }
        let query = ActorGroupNicknamesQueryWire(roomID: room, actorUserID: actor,
            afterUserID: nil, limit: 501)
        #expect(throws: ActorAdministrationWireError.invalidPageLimit) {
            try query.validateForDomain()
        }
        #expect(throws: ActorAdministrationWireError.invalidRetryAfter) {
            try ActorMembershipOutcomeWire.rateLimited(retryAfterSeconds: -1).domain()
        }
    }
}
