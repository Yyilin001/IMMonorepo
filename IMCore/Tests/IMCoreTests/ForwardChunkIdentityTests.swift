import Foundation
import Testing
@testable import IMCore

@Suite("Forward chunk UUID contract")
struct ForwardChunkIdentityTests {
    @Test("independent SHA-256 vectors produce stable PostgreSQL UUID identities")
    func goldenVectors() throws {
        let plan = try MessageForwardOperationID("00000000-0000-0000-0000-00000000f001")
        for (index, expected): (UInt64, String) in [
            (0, "1d1e704a-e947-8619-b3bf-ffcfbb08c6c2"),
            (1, "47abc49a-802a-8c56-946f-da825d438dd0"),
            (UInt64(Int64.max), "a69e8fad-86f7-8983-abe9-88956395f86c")
        ] {
            let actual = try ForwardChunkIdentity.operationID(planID: plan, chunkIndex: index)
            #expect(actual.uuidValue == UUID(uuidString: expected))
            #expect(actual.rawValue.count == 36)
        }
        let ids = try (0..<1_000).map { try ForwardChunkIdentity.operationID(planID: plan, chunkIndex: UInt64($0)) }
        #expect(Set(ids).count == 1_000)
        #expect(try ForwardChunkIdentity.operationID(planID: .init(uuid: UUID()), chunkIndex: 0) != ids[0])
    }

    @Test("invalid parents and unrepresentable storage indices fail before hashing")
    func invalidInputs() throws {
        #expect(throws: CoreError.invalidIdentifier) {
            try ForwardChunkIdentity.operationID(planID: .init("opaque-plan"), chunkIndex: 0)
        }
        #expect(throws: CoreError.invalidNonNegativeValue) {
            try ForwardChunkIdentity.operationID(planID: .init(uuid: UUID()), chunkIndex: UInt64(Int64.max) + 1)
        }
    }
}
