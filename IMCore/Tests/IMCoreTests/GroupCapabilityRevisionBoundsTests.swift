import IMCore
import Testing

struct GroupCapabilityRevisionBoundsTests {
    @Test(arguments: [UInt64(Int64.max) + 1, UInt64.max])
    func rejectsUnpersistableRevision(_ revision: UInt64) throws {
        #expect(throws: RevisionValidationError.outOfRange) {
            try GroupAnnouncementCommand(operationID: .init("announcement"), roomID: .init("room"),
                body: "Announcement", expectedRevision: revision)
        }
        #expect(throws: RevisionValidationError.outOfRange) {
            try GroupRolePermissionsCommand(operationID: .init("permissions"), roomID: .init("room"),
                role: .member, permissions: [], expectedRevision: revision)
        }
        #expect(throws: RevisionValidationError.outOfRange) {
            try GroupMemberRoleCommand(operationID: .init("role"), roomID: .init("room"),
                targetUserID: .init("member"), role: .admin, expectedMembershipRevision: revision)
        }
    }

    @Test(arguments: [UInt64(1), UInt64(Int64.max)])
    func preservesPositiveRevision(_ revision: UInt64) throws {
        #expect(try GroupAnnouncementCommand(operationID: .init("announcement"), roomID: .init("room"),
            body: "Announcement", expectedRevision: revision).expectedRevision == revision)
        #expect(try GroupRolePermissionsCommand(operationID: .init("permissions"), roomID: .init("room"),
            role: .member, permissions: [], expectedRevision: revision).expectedRevision == revision)
        #expect(try GroupMemberRoleCommand(operationID: .init("role"), roomID: .init("room"),
            targetUserID: .init("member"), role: .admin, expectedMembershipRevision: revision).expectedMembershipRevision == revision)
    }

    @Test("zero retains its distinct announcement and role fence semantics")
    func preservesZeroRevisionRules() throws {
        #expect(try GroupAnnouncementCommand(operationID: .init("announcement"), roomID: .init("room"),
            body: "First announcement", expectedRevision: 0).expectedRevision == 0)
        #expect(throws: CoreError.invalidPositiveValue) {
            try GroupRolePermissionsCommand(operationID: .init("permissions"), roomID: .init("room"),
                role: .member, permissions: [], expectedRevision: 0)
        }
        #expect(try GroupMemberRoleCommand(operationID: .init("role"), roomID: .init("room"),
            targetUserID: .init("member"), role: .admin, expectedMembershipRevision: 0).expectedMembershipRevision == 0)
    }
}
