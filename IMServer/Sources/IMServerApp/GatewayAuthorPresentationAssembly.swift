import IMServerApplication
import Foundation
import FluentKit
import IMActorApplication
import IMServer
import IMServerInfrastructure

/// Provider selection stays in the application root. Authorization and runtime
/// ownership below accept only the resource delivery port.
enum GatewayAuthorPresentationAssembly {
    static func build(controlDatabase: any Database, actors: RoomActorApplication,
                      delivery: any ResourceDelivery) async throws -> AuthorPresentationRuntime {
        let profiles = ResourceProfilePresentationService(controlDatabase: controlDatabase,
            authorization: .init(directory: actors.commands), avatars: .init(delivery: delivery))
        let runtime = AuthorPresentationRuntime(configuration: try .init(), ingressConfiguration: try .init(), readBatch: { requests in
            try await profiles.readMany(requests)
        }, readDiagnostics: { profiles.readDiagnostics.snapshot() }, closeReader: { await profiles.close() })
        do {
            try await runtime.startProfileChanges(PostgresAuthorProfileChangeReader(database: controlDatabase))
            return runtime
        } catch {
            await runtime.close()
            throw error
        }
    }

    /// Signs for the account resource-byte endpoint with the same configured backend registry.
    static func delivery(configuration: ResourceRuntimeConfiguration,
                         storage: ResourceStorageAssembly,
                         controlDatabase: any Database) async throws -> any ResourceDelivery {
        try await ResourceStorageReadiness.verify(database: controlDatabase, registry: storage.registry)
        return try SignedResourceDelivery(registry: storage.registry, baseURL: configuration.publicBaseURL,
            keyID: "local-v1", keys: ["local-v1": configuration.signingKey])
    }
}
