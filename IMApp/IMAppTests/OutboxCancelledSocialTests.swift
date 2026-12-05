import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
struct OutboxCancelledSocialTests {
    @Test("cancelled social actions do not enqueue or send", arguments: ["relationship", "block", "stranger", "user-add", "receipts"])
    func cancelledSocialAction(kind: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "im-app-cancelled-social-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account=UserID(uuid:UUID())
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "state.sqlite"), installationBinding: .init(value: UUID()),userID:account)
        do {
            let service=SocialOperationService(accountID:account,store:store,client:UnexpectedSocialOperationClient())
            let preferences=AccountPreferenceService(accountID:account,store:store,client:UnexpectedAccountPreferenceClient())
            let social = SocialOperationAdapter(service: .init(service: service))
            let stranger=OperationStrangerMessagePreferenceUpdater(service:preferences)
            let userAdd=OperationUserAddPreferenceUpdater(service:preferences)
            let receipts=OperationReadReceiptPreferenceUpdater(service:preferences)
            let target = UserID(uuid: UUID())
            let baseline = try SocialOperationSnapshot(actorUserID: account, targetUserID: target,
                relationshipState: .none, requestedByUserID: nil, relationshipRevision: 0, isBlocked: false, blockRevision: 0)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                switch kind {
                case "relationship": try await social.enqueueSocial(action: .relationship(.request), snapshot: baseline)
                case "block": try await social.enqueueSocial(action: .userBlock(.block), snapshot: baseline)
                case "stranger": _ = try await stranger.update(allowsStrangerMessages: false)
                case "user-add": _ = try await userAdd.update(allowsBeingAdded: false)
                default: _ = try await receipts.update(allowsDirectReadReceipts: false, allowsGroupReadReceipts: false)
                }
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(try await store.dueOperationWork(now:Date(),limit:32).isEmpty)
            try await store.close()
        } catch {
            try? await store.close()
            throw error
        }
    }
}

private struct UnexpectedSocialOperationClient:SocialOperationClient {
    func baseline(targetUserID:UserID) async throws -> SocialOperationSnapshot { Issue.record("cancelled action read baseline");throw CancellationError() }
    func submit(_ command:SocialOperationCommand) async throws -> SocialOperationRecoveryResult { Issue.record("cancelled action submitted");throw CancellationError() }
    func recover(_ command:SocialOperationCommand,action:OperationRecoveryRequest.Action) async throws -> SocialOperationRecoveryResult { throw CancellationError() }
}

private struct UnexpectedAccountPreferenceClient:AccountPreferenceClient {
    func baseline(kind:OperationKind) async throws -> AccountPreferenceSnapshot { Issue.record("cancelled setting read baseline");throw CancellationError() }
    func submit(_ command:AccountPreferenceCommand) async throws -> AccountPreferenceRecoveryResult { Issue.record("cancelled setting submitted");throw CancellationError() }
    func recover(_ command:AccountPreferenceCommand,action:OperationRecoveryRequest.Action) async throws -> AccountPreferenceRecoveryResult { throw CancellationError() }
}
