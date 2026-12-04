@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
import Foundation
import IMV2Core
@testable import IMV2ServerInfrastructure
import Testing

@Suite("V2 direct messaging service")
struct V2DirectMessagingServiceTests {
    @Test("Stranger quota windows reject non-finite and unencodable durations")
    func strangerWindowConfigurationBounds() throws {
        for window in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude,
                       Double(Int64.max) / 1_000_000, 0, -1] {
            #expect(throws: V2DirectMessagingPolicyError.invalidLimit) {
                try V2StrangerMessagePolicy(maximumMessagesPerWindow: 3, window: window)
            }
        }
        for window in [0.0000001, 0.1234567, 86_400] {
            #expect(try V2StrangerMessagePolicy(maximumMessagesPerWindow: 3, window: window).window == window)
        }
    }

    @Test("room-owner direct route fence is valid PostgreSQL text")
    func roomOwnerRouteLockKeyIsTextSafe() {
        let lower = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let higher = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let key = roomOwnerDirectRouteLockKey(.init(lower: lower, higher: higher))

        #expect(!key.utf8.contains(0))
        #expect(key == "room-route:00000000-0000-0000-0000-000000000001:00000000-0000-0000-0000-000000000002")
    }

    @Test("rejects opening a direct room with oneself before persistence")
    func rejectsSelfTarget() throws {
        let user = UserID(uuid: UUID())
        #expect(throws: V2DirectRoomOperationValidationError.invalidCommand) {
            try V2DirectRoomOperationCommand(actorUserID: user, operationID: .init(uuid: UUID()), targetUserID: user, firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
        }
    }
}
