import Foundation
import IMServerApplication
import IMServerContracts
import IMServerInfrastructure

/// Shared account/gateway composition. Business services receive only ports and allocation.
public struct ResourceStorageAssembly: Sendable {
    public let registry: ResourceStorageRegistry
    public let ossClients: [StorageBinding: OSSClient]
    private let allocators: [StorageBinding: @Sendable () throws -> StoredObjectReference]

    public static func build(configuration: ResourceBackendConfiguration,
                             environment: any RuntimeEnvironment) async throws -> Self {
        var clients: [StorageBinding: OSSClient] = [:]
        var storages: [any ObjectStorage] = []
        var allocators: [StorageBinding: @Sendable () throws -> StoredObjectReference] = [:]
        do {
            for entry in configuration.entries {
                let binding = try entry.binding
                switch entry.providerKind {
                case .local:
                    guard let directory = entry.directory else { throw ResourceProviderError.configurationInvalid }
                    let storage = try LocalResourceStorage(root: URL(fileURLWithPath: directory, isDirectory: true)
                        .appendingPathComponent("sealed-resources"), binding: binding)
                    storages.append(storage)
                    allocators[binding] = { try storage.allocate() }
                case .oss:
                    guard let oss = entry.oss else { throw ResourceProviderError.configurationInvalid }
                    let client = OSSClient(configuration: try .init(bucket: oss.bucket, region: oss.region,
                        endpoint: oss.endpoint, prefix: oss.prefix, binding: binding),
                        credentials: .init(environment: environment, prefix: oss.credentialEnvironmentPrefix ?? "IM_OSS_"))
                    clients[binding] = client
                    try await client.verifyReadiness()
                    let storage = OSSObjectStorage(client: client)
                    storages.append(storage)
                    allocators[binding] = { try storage.allocate() }
                }
            }
            return try .init(registry: .init(storages: storages, defaultBinding: configuration.defaultBinding),
                             ossClients: clients, allocators: allocators)
        } catch {
            for client in clients.values { try? await client.shutdown() }
            throw error
        }
    }
    public func allocate(binding: StorageBinding) throws -> StoredObjectReference {
        guard let allocate = allocators[binding] else { throw ResourceProviderError.configurationInvalid }
        return try allocate()
    }
    public func shutdown() async {
        for client in ossClients.values { try? await client.shutdown() }
    }
}
