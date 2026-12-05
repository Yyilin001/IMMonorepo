import IMCore
import Testing

@Suite("group room creation contract")
struct GroupMessagingTests {
    @Test("group capacity boundaries are deterministic and inclusive")
    func capacityClassBoundary() {
        let policy = GroupCapacityPolicy()
        #expect(GroupCapacityClass(rawValue: "standard") == .standard)
        #expect(GroupCapacityClass(rawValue: "large") == .large)
        #expect(GroupCapacityClass(rawValue: "standard_fanout") == nil)
        #expect(GroupCapacityClass(rawValue: "large_group_hybrid") == nil)
        #expect(policy.capacityClass(forInitialMemberCount: 0) == nil)
        #expect(policy.capacityClass(forInitialMemberCount: 100_000) == .large)
        #expect(policy.capacityClass(forInitialMemberCount: 100_001) == nil)
        #expect(policy.capacityClass(forInitialMemberCount: 5_000) == .standard)
        #expect(policy.capacityClass(forInitialMemberCount: 5_001) == .large)
        #expect(policy.acceptsInitialMemberCount(5_000, mode: .standard))
        #expect(!policy.acceptsInitialMemberCount(5_000, mode: .large))
        #expect(!policy.acceptsInitialMemberCount(5_001, mode: .standard))
    }

    @Test("canonicalizes the initial membership order")
    func canonicalizesMembers() throws {
        let actor = try UserID("00000000-0000-0000-0000-000000000901")
        let later = try UserID("00000000-0000-0000-0000-000000000903")
        let earlier = try UserID("00000000-0000-0000-0000-000000000902")
        let command = try makeIntent(
            actorUserID: actor,
            operationID: .init("00000000-0000-0000-0000-000000000904"),
            title: "  项目群  ",
            capacityClass: .standard,
            initialMemberUserIDs: [later, earlier]
        )

        #expect(command.title == "项目群")
        #expect(command.initialMemberCount == 2)
        let canonical = try GroupCreationAudience.canonical([later, earlier], actorUserID: actor)
        #expect(canonical == [earlier, later])
        #expect(command.audienceDigest == (try GroupCreationAudience.digest(canonical)))
    }

    @Test("rejects blank, oversized, duplicate, and owner initial members")
    func rejectsInvalidInput() throws {
        let actor = try UserID("00000000-0000-0000-0000-000000000905")
        let other = try UserID("00000000-0000-0000-0000-000000000906")
        let operation = try GroupRoomOperationID("00000000-0000-0000-0000-000000000907")

        #expect(throws: GroupCreationValidationError.invalidIntent) {
            try makeIntent(actorUserID: actor, operationID: operation, title: " \n", capacityClass: .standard, initialMemberUserIDs: [])
        }
        #expect(throws: GroupCreationValidationError.invalidIntent) {
            try makeIntent(actorUserID: actor, operationID: operation, title: String(repeating: "a", count: 121), capacityClass: .standard, initialMemberUserIDs: [])
        }
        #expect(throws: GroupCreationValidationError.invalidIntent) {
            try makeIntent(actorUserID: actor, operationID: operation, title: "群", capacityClass: .standard, initialMemberUserIDs: [other, other])
        }
        #expect(throws: GroupCreationValidationError.invalidIntent) {
            try makeIntent(actorUserID: actor, operationID: operation, title: "群", capacityClass: .standard, initialMemberUserIDs: [actor])
        }
    }
    private func makeIntent(actorUserID: UserID, operationID: GroupRoomOperationID,
                            title: String, capacityClass: GroupCapacityClass,
                            initialMemberUserIDs: [UserID]) throws -> GroupCreationIntent {
        let members = try GroupCreationAudience.canonical(initialMemberUserIDs, actorUserID: actorUserID)
        return try GroupCreationIntent(
            identity: .init(accountID: actorUserID, scope: .account(actorUserID), operation: .groupRoom(operationID)),
            title: title, capacityClass: capacityClass, initialMemberCount: members.count,
            audienceDigest: GroupCreationAudience.digest(members), firstSubmissionDeadlineMilliseconds: 600_000
        )
    }

}
