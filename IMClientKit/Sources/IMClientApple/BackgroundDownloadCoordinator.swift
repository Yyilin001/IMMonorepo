import IMClientRuntime
import IMClientNetwork
import IMClientPlatform
import IMCore
import Foundation
#if os(iOS)
extension BackgroundDownloadCoordinator {
    public nonisolated static func native(accountID: UserID, store: GRDBLocalSyncStore,
        scheduler: AccountWorkScheduler, resources: ResourceCenter,
        resolver: any ClientMediaDownloadTargetResolver) async throws -> BackgroundDownloadCoordinator {
        try await resources.withBackgroundSetup(onCancelledValue: { await $0.close() }) { files, scope in
            guard accountID == scope.accountID, try await store.resourceFileJournal().accountID() == accountID else { throw AccountStorageError.scopeMismatch }
            let id = try await store.backgroundSessionID(), root = scope.backgroundDirectory
            try Task.checkCancellation()
            return try .init(sessionID: id, accountID: accountID, store: store, scheduler: scheduler,
                resolver: resolver, driver: NativeBackgroundSession.sharedDownload(sessionID: id, root: root), files: files, root: root)
        }
    }

}
#endif
