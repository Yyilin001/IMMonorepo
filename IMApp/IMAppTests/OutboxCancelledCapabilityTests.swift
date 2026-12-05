import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
struct OutboxCancelledCapabilityTests {
    @Test("cancelled conversation state action does not enqueue or send")
    func cancelledCapability() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "im-app-cancelled-capability-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "state.sqlite"), installationBinding: .init(value: UUID()), userID: .init("cancelled-user"))
        do {
            let now = Date(timeIntervalSince1970: 1_000)
            let service = PersonalPreferenceService(accountID: try .init("cancelled-user"), store: store, transport: UnexpectedCapabilityTransport(), recovery: UnexpectedRecovery())
            let state = OutboxConversationStateChanger(service: service)
            let room = RoomID(uuid: UUID())
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await state.setState(roomID: room.rawValue, isPinned: true, isArchived: true, muteUntil: nil)
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(try await store.preparePersonalPreferences(accountID: .init("cancelled-user"), now: now) == 0)
            #expect(try await store.dueOperationWork(now: now).isEmpty)
            try await store.close()
        } catch {
            try? await store.close()
            throw error
        }
    }
}

private struct UnexpectedCapabilityTransport: ClientConversationCapabilitiesTransport {
    func setConversationState(command: ConversationStateCommand) async throws -> PersonalPreferenceReceipt {
        Issue.record("cancelled conversation state must not reach transport")
        throw CancellationError()
    }
}

private struct UnexpectedRecovery: PersonalPreferenceRecovering {
    func recover(_ request: PersonalPreferenceRecoveryRequest) async throws -> PersonalPreferenceRecoveryResult {
        Issue.record("cancelled action must not recover")
        throw CancellationError()
    }
}
