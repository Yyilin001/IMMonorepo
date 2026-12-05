import Foundation
import IMCore
import IMClientRuntime

/// Account-wide profile authority/cache; each window retains its own repository activation.
/// Names and own-profile updates share the account lifetime and existing durable command identities.
public actor ProfileService {
    public nonisolated let accountID: UserID
    public nonisolated let presentations: ProfilePresentationRepository
    public nonisolated let projections: ProfileRepository
    public nonisolated let names: ProfileNameService
    private let lifetime = DirectoryLifetime()
    private var own: OwnProfileService?
    private var closed = false
    public init(accountID: UserID, store: GRDBLocalSyncStore, presentations: ProfilePresentationRepository, names: NameOperationService) {
        self.accountID = accountID; self.presentations = presentations
        projections = .init(store: store, reader: ProfileProjectionReader(presentations: presentations))
        self.names = .init(service: names, lifetime: lifetime)
    }
    /// Composition entry: installs the account's own-profile command dependency once.
    public func ownProfile(using service: ProfileIntentService) throws -> OwnProfileService {
        guard !closed else { throw DirectoryServiceError.closed }
        if let own { return own }
        let result = OwnProfileService(service: service, lifetime: lifetime); own = result
        return result
    }
    /// Retrieves the own-profile service installed by the platform composition.
    public func ownProfile() throws -> OwnProfileService {
        guard !closed else { throw DirectoryServiceError.closed }
        guard let own else { throw DirectoryServiceError.invalidInput }
        return own
    }
    public func close() async {
        closed = true
        await lifetime.close()
        await projections.close()
        await presentations.close()
    }
}
