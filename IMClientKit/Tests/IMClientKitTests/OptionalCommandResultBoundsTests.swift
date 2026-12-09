import Foundation
import GRDB
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

struct OptionalCommandResultBoundsTests {
    @Test("member administration persisted proofs require complete bounded integers",
          arguments: ["muteSequence", "muteRevision", "removalSequence", "removalRevision"],
          [nil, Int64.min, -1, 0, 1, Int64.max] as [Int64?])
    func memberAdministrationProof(kind: String, value: Int64?) throws {
        let removal = kind.hasPrefix("removal")
        let intent = try MemberAdministrationIntent(roomID: .init(uuid: UUID()), actorUserID: .init(uuid: UUID()),
            operationID: .init(uuid: UUID()), targetUserID: .init(uuid: UUID()),
            action: removal ? .remove : .mute(untilMilliseconds: 2_000), reasonCode: .init("test_reason"),
            expectedMembershipRevision: 0, confirmedUntilMilliseconds: 1_000)
        let outcome: MemberAdministrationTerminalOutcome = removal
            ? .applied(.removed(membershipRevision: 1, roomSequence: 1, eventID: .init(uuid: UUID())))
            : .applied(.muted(untilMilliseconds: 2_000, membershipRevision: 0, roomSequence: 1, eventID: .init(uuid: UUID())))
        let receipt = try MemberAdministrationReceipt(identity: intent.identity, fingerprint: intent.fingerprint,
            outcome: outcome, resolvedAtMilliseconds: 900)
        let field = kind.hasSuffix("Revision") ? "membershipRevision" : "roomSequence"
        let encoded = try JSONEncoder().encode(receipt)
        func replace(_ object: Any) -> Any {
            guard let dictionary = object as? [String: Any] else { return object }
            var result = dictionary.mapValues(replace)
            if dictionary[field] != nil {
                if let value { result[field] = NSNumber(value: value) }
                else { result[field] = NSNull() }
            }
            return result
        }
        let bytes = try JSONSerialization.data(withJSONObject: replace(JSONSerialization.jsonObject(with: encoded)))
        if let value, value > 0 || (value == 0 && kind == "muteRevision") {
            let decoded = try JSONDecoder().decode(MemberAdministrationReceipt.self, from: bytes)
            switch decoded.outcome {
            case .applied(.muted(_, let revision, let sequence, _)), .applied(.removed(let revision, let sequence, _)):
                #expect((kind.hasSuffix("Revision") ? revision : sequence) == UInt64(value))
            default: Issue.record("Expected a complete applied proof")
            }
        } else {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(MemberAdministrationReceipt.self, from: bytes) }
        }
    }

    @Test(arguments: ["send"],
          [nil, Int64.min, -1, 0, 1, Int64.max] as [Int64?])
    func persistedResults(kind: String, value: Int64?) throws {
        func decodedValue() throws -> UInt64? {
            guard let value else { return nil }
            return try MessageOperationAcceptance(messageID:.init(uuid:UUID()),roomSequence:UInt64(exactly:value) ?? 0).roomSequence
        }
        if let value, value <= 0 {
            #expect(throws:(any Error).self) { _ = try decodedValue() }
        } else {
            #expect(try decodedValue() == value.map(UInt64.init))
        }
    }
}
