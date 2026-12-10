@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("group creation admission values")
struct GroupMessagingServiceTests {
    @Test("Frozen command counts reserve room for the owner without overflow", arguments: [Int.min, -1, 0, 499, 500, 99_999, 100_000, Int.max - 1, Int.max])
    func stagedCommandCountBounds(count: Int) throws {
        let actor = UserID(uuid: UUID())
        let identity = try OperationIdentity(accountID: actor, scope: .account(actor), operation: .groupRoom(.init(uuid: UUID())))
        func command() throws -> GroupCreationIntent {
            let mode = count >= GroupCapacityPolicy.standardMaximumMembers ? GroupCapacityClass.large : .standard
            return try .init(identity: identity, title: "boundary", capacityClass: mode,
                initialMemberCount: count, audienceDigest: GroupCreationAudience.digest([]), firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
        }
        if count < 0 || count >= 100_000 {
            #expect(throws: GroupCreationValidationError.invalidIntent) { try command() }
        } else {
            let value = try command()
            #expect(value.initialMemberCount + 1 == count + 1)
            #expect(value.capacityClass == GroupCapacityPolicy().capacityClass(forInitialMemberCount: count + 1))
        }
    }

    @Test("Manifest page numbers fit the PostgreSQL integer column",
          arguments: [Int.min, -1, 0, Int(Int32.max), Int(Int32.max) + 1, Int.max])
    func manifestPageNumberBounds(number: Int) throws {
        let members = [UserID(uuid: UUID())]
        if number < 0 || number > Int(Int32.max) {
            #expect(throws: GroupRoomCreationIntentStoreError.invalidIntent) {
                try GroupRoomCreationManifestPage(pageNumber: number, memberUserIDs: members, isFinal: true)
            }
        } else {
            let page = try GroupRoomCreationManifestPage(pageNumber: number, memberUserIDs: members, isFinal: true)
            #expect(page.pageNumber == number)
            #expect(page.digest.count == 32)
            #expect(page == (try GroupRoomCreationManifestPage(pageNumber: number, memberUserIDs: members, isFinal: true)))
        }
    }

    @Test("The frozen audience is canonical and excludes its owner")
    func forwardsCanonicalAudience() throws {
        let actor = UserID(uuid: UUID()), first = UserID(uuid: UUID()), second = UserID(uuid: UUID())
        let canonical = try GroupCreationAudience.canonical([second, first], actorUserID: actor)
        #expect(canonical == [first, second].sorted { $0.uuidValue!.uuidString < $1.uuidValue!.uuidString })
        #expect(throws: GroupCreationValidationError.invalidIntent) { try GroupCreationAudience.canonical([actor], actorUserID: actor) }
        #expect(throws: GroupCreationValidationError.invalidIntent) { try GroupCreationAudience.canonical([first, first], actorUserID: actor) }
    }

    @Test("Group capacity policy promotes standard to large above 500 members one-way up to 100,000")
    func capacityPolicyOneWayPromotion() {
        let policy = GroupCapacityPolicy()
        #expect(policy.resolvedCapacityClass(current: .standard, nextMemberCount: 1) == .standard)
        #expect(policy.resolvedCapacityClass(current: .standard, nextMemberCount: GroupCapacityPolicy.standardMaximumMembers) == .standard)
        #expect(policy.resolvedCapacityClass(current: .standard, nextMemberCount: GroupCapacityPolicy.standardMaximumMembers + 1) == .large)
        #expect(policy.resolvedCapacityClass(current: .standard, nextMemberCount: GroupCapacityPolicy.largeMaximumMembers) == .large)
        #expect(policy.resolvedCapacityClass(current: .standard, nextMemberCount: GroupCapacityPolicy.largeMaximumMembers + 1) == nil)
        #expect(policy.resolvedCapacityClass(current: .standard, nextMemberCount: 0) == nil)
        #expect(policy.resolvedCapacityClass(current: .standard, nextMemberCount: -1) == nil)

        // Already-large groups never downgrade when member count drops to or below 500.
        #expect(policy.resolvedCapacityClass(current: .large, nextMemberCount: 1) == .large)
        #expect(policy.resolvedCapacityClass(current: .large, nextMemberCount: GroupCapacityPolicy.standardMaximumMembers) == .large)
        #expect(policy.resolvedCapacityClass(current: .large, nextMemberCount: GroupCapacityPolicy.largeMaximumMembers) == .large)
        #expect(policy.resolvedCapacityClass(current: .large, nextMemberCount: GroupCapacityPolicy.largeMaximumMembers + 1) == nil)
    }
}
