#if DEBUG
import Foundation
import IMClientKit
import IMCore
import SwiftUI

/// Opt-in, UUID-scoped UI fixture: real journal, engines, services and views;
/// only remote authorization/recovery and unavailable byte I/O are substituted.
/// It runs exclusively behind the signed-out DEBUG test launch mode.
struct GroupAvatarRecoveryUITestView: View {
    @State private var groupAvatarRecoveryTestPath = NavigationPath()

    private enum State { case loading, ready(RecoveryUIFixture), failed, cleaned }
    let scope: UUID
    let cleanup: Bool
    @State private var state: State = .loading

    var body: some View {
        NavigationStack(path: $groupAvatarRecoveryTestPath) {
            switch state {
            case .loading: ProgressView()
            case .failed: Text("测试资源初始化失败").accessibilityIdentifier("im.resource-test.failed")
            case .cleaned: Text("测试数据已清理").accessibilityIdentifier("im.resource-test.cleaned")
            case .ready(let fixture):
                ConversationSettingsView(store: fixture.conversation, focusMessage: { _ in })
            }
        }
        .task { await run() }
    }

    private func run() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("resource-ui-" + scope.uuidString, isDirectory: true)
        do {
            if cleanup {
                if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
                state = .cleaned; return
            }
            let fixture = try await RecoveryUIFixture.make(scope: scope, directory: directory)
            if Task.isCancelled { await fixture.close(); return }
            state = .ready(fixture)
            do {
                try await fixture.journal.runResourcePreparation { try await fixture.intents.recoverOnce() }
            } catch { }
            state = .loading
            await fixture.close()
        } catch { if !Task.isCancelled { state = .failed } }
    }
}

@MainActor
private struct RecoveryUIFixture {
    let conversation: ConversationDetailStore
    let manager: GroupAvatarManagementService
    let intents: GroupAvatarIntentEngine
    let transfers: ResourceTransferEngine
    let notifier: ProjectionChangeNotifier
    let journal: GRDBLocalSyncStore
    let resources: ResourceCenter

    static func make(scope: UUID, directory: URL) async throws -> Self {
        try await AccountActivationScope.withPrepared { activation in
            let actor = UserID(uuid: scope), device = DeviceID(uuid: scope)
            let storage = try await AccountStorageDirectory(root: directory, cacheRoot: directory.appending(path: "cache-scopes")).openScope(accountID: actor)
            let journal = try await LocalStoreBootstrapper(bindingStore: RecoveryUIBinding(value: scope))
                .open(databaseURL: storage.database.primary, userID: actor)
            activation.onDiscard { try await journal.close() }
            let resources = try await ResourceCenter.make(scope: storage, store: journal)
            activation.onDiscard { await resources.close() }
            let boundary = RecoveryUIBoundary(actor: actor, device: device, resolves: ProcessInfo.processInfo.arguments.contains("ui-testing-resource-resolve"))
            let transfers = ResourceTransferEngine(store: journal, control: boundary, executor: boundary, resources: resources)
            activation.onDiscard { await transfers.close() }
            let intents = GroupAvatarIntentEngine(actorUserID: actor, store: journal, transfers: transfers, submissions: boundary, recovery: boundary)
            activation.onDiscard { await intents.close() }
            let manager = GroupAvatarManagementService(actorUserID: actor, deviceID: device, store: journal, intents: intents,
                reader: boundary, capabilities: boundary, resources: resources)
            activation.onDiscard { await manager.close() }
            let notifier = ProjectionChangeNotifier(localStore: journal)
            activation.onDiscard { await notifier.finish() }
            let command = try GroupAvatarCommand(operationID: .init(uuid: scope), roomID: .init(uuid: scope), expectedRevision: 0, mutation: .remove)
            if try await journal.groupAvatarIntent(command.operationID) == nil {
                _ = try await journal.freezeGroupAvatarIntent(actorUserID: actor, command: command, uploadJobID: nil)
                _ = try? await intents.resume(command.operationID)
            }
            let conversation = ConversationDetailStore(environment: .init(userID: actor.rawValue,
                projections: .init(dataSource: GRDBConversationDataSource(localStore: journal, requestLatestVisible: { _ in })),
                groups: .init(avatarManager: manager), media: .init(attachmentStager: boundary),
                runtime: .init(projectionChangeNotifier: notifier)),
                context: .init(roomID: command.roomID.rawValue, title: "头像测试群", kind: .group))
            try Task.checkCancellation()
            try activation.adopt()
            return .init(conversation: conversation, manager: manager, intents: intents, transfers: transfers, notifier: notifier, journal: journal, resources: resources)
        }
    }

    func close() async {
        await manager.close(); await intents.close(); await transfers.close(); await notifier.finish()
        await resources.close(); try? await journal.close()
    }
}

private struct RecoveryUIBinding: InstallationBindingStore {
    let value: UUID
    func load() -> LocalInstallationBinding? { .init(value: value) }
    func save(_ binding: LocalInstallationBinding) throws {
        guard binding.value == value else { throw InstallationBindingStoreError.malformedRecord }
    }
    func delete() throws { throw InstallationBindingStoreError.unavailable }
}

private struct RecoveryUIBoundary: GroupAvatarPresentationReading, ResourceCapabilityReading,
    GroupAvatarCommandSubmitting, GroupAvatarOperationRecovering, ResourceUploadControlling,
    ResourcePlanExecuting, ConversationAttachmentStaging {
    let actor: UserID, device: DeviceID
    let resolves: Bool
    func readGroupAvatar(roomID: RoomID) throws -> GroupAvatarPresentation { throw GroupAvatarReadError.forbidden }
    func capabilities() throws -> ResourceCapabilities { throw GroupAvatarManagementError.unavailable }
    func submitGroupAvatar(_ command: GroupAvatarCommand) throws -> GroupAvatarCommandResponse { throw GroupAvatarSubmissionError.authorizationDenied }
    func recoverGroupAvatar(_ request: GroupAvatarRecoveryRequest) throws -> GroupAvatarRecoveryResponse {
        guard resolves else { throw GroupAvatarSubmissionError.outcomeUnknown }
        return try .init(actorUserID: actor, deviceID: device, request: request, result: .closed)
    }
    func create(_ request: ResourceUploadRequest) throws -> ResourceUploadSession { throw GroupAvatarManagementError.unavailable }
    func status(_ locator: ResourceUploadLocator) throws -> ResourceUploadSession { throw GroupAvatarManagementError.unavailable }
    func target(_ session: ResourceUploadSession) throws -> ResourceTransferPlan? { throw GroupAvatarManagementError.unavailable }
    func finalize(_ session: ResourceUploadSession) throws -> ResourceUploadSession { throw GroupAvatarManagementError.unavailable }
    func cancel(_ session: ResourceUploadSession) throws -> ResourceUploadSession { throw GroupAvatarManagementError.unavailable }
    func upload(fileURL: URL, plan: ResourceTransferPlan) throws { throw GroupAvatarManagementError.unavailable }
    func stageImportedFile(at sourceURL: URL, purpose: LocalResourceAssetPurpose) throws -> StagedConversationAttachment { throw GroupAvatarManagementError.unavailable }
    func stageNormalizedPhoto(_ photo: NormalizedPhoto, purpose: LocalResourceAssetPurpose) throws -> StagedConversationAttachment { throw GroupAvatarManagementError.unavailable }
    func selectedAttachments(purpose: LocalResourceAssetPurpose) -> [StagedConversationAttachment] { [] }
    func borrow(_ context: LocalResourceReadContext) throws -> ResourceFileLease { throw ResourceStorageError.unavailable }
    func discard(_ attachment: StagedConversationAttachment) { }
}
#endif
