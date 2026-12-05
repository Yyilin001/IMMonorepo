// Test-only adapter; production requests use RoomRef clients.
@testable import IMServerContracts
import Foundation
import IMCore

struct ConversationCapabilitiesTestService: GatewayConversationCapabilitiesHandling {
    private let store: any ConversationCapabilitiesStore
    private let now: @Sendable () -> Date
    init(store: any ConversationCapabilitiesStore, now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.now = now
    }
    func setConversationState(actorUserID: UserID, command: ConversationStateCommand) async throws
        -> PersonalPreferenceReceipt
    { try await store.setConversationState(actorUserID: actorUserID, command: command, now: now()) }
}
