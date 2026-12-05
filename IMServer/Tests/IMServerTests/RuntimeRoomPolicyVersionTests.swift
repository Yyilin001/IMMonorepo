import Foundation
import Foundation
import Testing
import IMServerApplication
@testable import IMServerInfrastructure

struct RuntimeRoomPolicyVersionTests {
    @Test("only confirmed ordinary conversations may omit stranger facts", arguments: [false, true], [false, true])
    func replyDependency(confirmed: Bool, special: Bool) throws {
        let sender = UUID(), recipient = UUID(), pair = DirectSendControlPair(sender: sender, recipient: recipient)
        let accounts = try [sender, recipient].map { user in
            try PolicyFactsSnapshot(scope: .account(user), version: 1,
                facts: .account(.init(userID: user, isActive: true,
                    specialKind: special && user == recipient ? "customer_support" : nil,
                    specialStatus: special && user == recipient ? "active" : nil,
                    allowsServiceMessages: nil, allowsCustomerMessages: nil)))
        }
        let social = try PolicyFactsSnapshot(scope: .pair(sender, recipient), version: 1,
            facts: .pair(.init(blocked: true, isFriend: false)))
        if confirmed && !special {
            let policy = try #require(CurrentRoomPolicySnapshot.direct(pair: pair, snapshots: accounts + [social],
                recipientReplyConfirmed: confirmed).policy)
            #expect(policy.blocked)
            #expect(!policy.isFriend && !policy.allowsStrangers)
            #expect(policy.stateVersions?.count == 3)
        } else {
            #expect(throws: PolicyAuthorizationLifecycleError.invalidRequest) {
                _ = try CurrentRoomPolicySnapshot.direct(pair: pair, snapshots: accounts + [social],
                    recipientReplyConfirmed: confirmed)
            }
        }
    }

    @Test("restored policy facts still invalidate room projection state after a version change")
    func restoredFactsRetainChangedVersion() throws {
        let sender = UUID(), recipient = UUID()
        let accounts = try [sender, recipient].map { user in
            try PolicyFactsSnapshot(scope: .account(user), version: 1,
                facts: .account(.init(userID: user, isActive: true, specialKind: nil,
                    specialStatus: nil, allowsServiceMessages: nil, allowsCustomerMessages: nil)))
        }
        let before = try PolicyFactsSnapshot(scope: .pair(sender, recipient), version: 1,
            facts: .pair(.init(blocked: false, isFriend: true)))
        let restored = try PolicyFactsSnapshot(scope: .pair(sender, recipient), version: 3,
            facts: .pair(.init(blocked: false, isFriend: true)))
        let initial = try #require(CurrentRoomPolicySnapshot.direct(pair: .init(sender: sender, recipient: recipient),
            snapshots: accounts + [before]).policy)
        let current = try #require(CurrentRoomPolicySnapshot.direct(pair: .init(sender: sender, recipient: recipient),
            snapshots: accounts + [restored]).policy)
        #expect(initial.sender == current.sender && initial.recipient == current.recipient)
        #expect(initial.isFriend == current.isFriend && initial.blocked == current.blocked)
        #expect(initial != current)
    }
    @Test("typed policy versions keep the existing string-key JSON representation")
    func versionSerialization() throws {
        let first = UUID(), second = UUID()
        let pair = PolicyAuthorizationScope.pair(first, second).canonical
        let versions = DirectSendPolicyVersions(values: [.account(first): 2, pair: 5])
        let encoded = try JSONEncoder().encode(versions)
        let legacy = try JSONDecoder().decode([String: Int64].self, from: encoded)
        #expect(legacy == [PolicyAuthorizationScope.account(first).key: 2, pair.key: 5])
        #expect(try JSONDecoder().decode(DirectSendPolicyVersions.self, from: encoded) == versions)
        let reverseKey = "pair:" + second.uuidString.lowercased() + ":" + first.uuidString.lowercased()
        let forwardKey = "pair:" + first.uuidString.lowercased() + ":" + second.uuidString.lowercased()
        let duplicate = try JSONEncoder().encode([forwardKey: 1, reverseKey: 1])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(DirectSendPolicyVersions.self, from: duplicate)
        }
    }

}
