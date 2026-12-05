import IMClientRuntime
import IMClientNetwork
import IMClientPlatform
import IMCore
import Foundation
#if os(iOS)
extension BackgroundTransferCoordinator {
    public nonisolated static func native(store:GRDBLocalSyncStore,scheduler:AccountWorkScheduler,
                                         resources:ResourceCenter,activationID:UUID,diagnostics:NetworkDiagnostics? = nil) async throws -> BackgroundTransferCoordinator {
        try await resources.withBackgroundSetup(onCancelledValue: { await $0.close() }) { files, scope in
            guard try await store.resourceFileJournal().accountID() == scope.accountID else { throw AccountStorageError.scopeMismatch }
            let id=try await store.backgroundSessionID(),root=scope.backgroundDirectory
            try Task.checkCancellation()
            let driver=try NativeBackgroundSession.shared(sessionID:id,root:root)
            return try .init(sessionID:id,activationID:activationID,store:store,scheduler:scheduler,driver:driver,files:files,root:root,diagnostics:diagnostics)
        }
    }

}
#endif
