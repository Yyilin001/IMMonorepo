import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Account coverage recovery inbox")
struct AccountRoomChangeInboxTests {
    @Test func boundaryIsConsumedOnce() throws {
        let epoch = UUID()
        var inbox = AccountRoomChangeInbox()
        try inbox.begin(epoch: epoch.wireBytes)
        var reset = IMAccountRoomResyncRequired(); reset.connectionEpoch = epoch.wireBytes
        try inbox.accept(reset); try inbox.accept(reset)
        #expect(inbox.next() == .resyncRequired(epoch: epoch))
        try inbox.accept(reset)
        #expect(inbox.next() == nil)
    }

    @Test func identityIsRequired() throws {
        let epoch = UUID()
        var inbox = AccountRoomChangeInbox()
        var reset = IMAccountRoomResyncRequired(); reset.connectionEpoch = epoch.wireBytes
        #expect(throws: AccountRoomChangeError.notStarted) { try inbox.accept(reset) }
        try inbox.begin(epoch: UUID().wireBytes)
        #expect(throws: AccountRoomChangeError.wrongEpoch) { try inbox.accept(reset) }
    }

    @Test func replacementWaitsForConsumedBoundary() throws {
        let old = UUID(), next = UUID()
        var inbox = AccountRoomChangeInbox()
        try inbox.begin(epoch: old.wireBytes)
        #expect(throws: AccountRoomChangeError.invalidNotification) { try inbox.begin(epoch: next.wireBytes) }
        var reset = IMAccountRoomResyncRequired(); reset.connectionEpoch = old.wireBytes
        try inbox.accept(reset)
        #expect(throws: AccountRoomChangeError.invalidNotification) { try inbox.begin(epoch: next.wireBytes) }
        #expect(inbox.next() == .resyncRequired(epoch: old))
        #expect(throws: AccountRoomChangeError.invalidNotification) { try inbox.begin(epoch: old.wireBytes) }
        try inbox.begin(epoch: next.wireBytes)
        #expect(inbox.next() == nil)
        #expect(throws: AccountRoomChangeError.wrongEpoch) { try inbox.accept(reset) }
        reset.connectionEpoch = next.wireBytes
        try inbox.accept(reset)
        #expect(inbox.next() == .resyncRequired(epoch: next))
    }
}
