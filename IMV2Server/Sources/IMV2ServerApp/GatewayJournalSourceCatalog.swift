import Foundation
import FluentKit
import IMV2Core
import IMV2ActorContracts
import IMV2ServerContracts
import IMV2ServerInfrastructure

/// Trusted configuration binds logical service-authorized shard aliases to a
/// physical database's persistent identity. Wire sourceID remains that logical
/// alias; the URL and process incarnation never become database identity.
struct GatewayJournalSourceCatalog: Sendable {
    struct Entry: Sendable {
        let identity: V2RealtimeJournalSourceIdentity
        let store: PostgresV2RealtimeChangeJournalStore
        let isAuthenticationSource: Bool
    }
    enum CatalogError: Error, Equatable, Sendable {
        case invalidConfiguration, unknownSource, identityChanged, sourceNotReady
    }
    let logicalAliases: Set<String>
    let canonicalAlias: String
    private let sourceEntry: Entry

    static func load(logicalAliases: Set<String>, database: any Database, schema: String,
                     isAuthenticationSource: Bool) async throws -> Self {
        guard let canonicalAlias = logicalAliases.min(), logicalAliases.count <= 256,
              logicalAliases.allSatisfy({ alias in
                  alias.utf8.count <= 128 && alias.range(of: "^[A-Za-z0-9_.:-]+$", options: .regularExpression) != nil
              }) else { throw CatalogError.invalidConfiguration }
        try await V2RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
        let store = try PostgresV2RealtimeChangeJournalStore(database: database, schema: schema)
        return Self(logicalAliases: logicalAliases, canonicalAlias: canonicalAlias,
            sourceEntry: .init(identity: try await store.sourceIdentity(), store: store, isAuthenticationSource: isAuthenticationSource))
    }

    func entry(logicalAlias: String) throws -> Entry {
        guard logicalAliases.contains(logicalAlias) else { throw CatalogError.unknownSource }
        return sourceEntry
    }

    func authorizedAliases(for alias: String) throws -> Set<String> {
        guard logicalAliases.contains(alias) else { throw CatalogError.unknownSource }
        guard alias == canonicalAlias else { throw CatalogError.invalidConfiguration }
        return logicalAliases
    }
    func source(logicalAlias: String, partitionID: Int) throws -> V2RealtimeJournalSource {
        guard (0..<256).contains(partitionID) else { throw CatalogError.invalidConfiguration }
        let entry = try entry(logicalAlias: logicalAlias)
        return .init(sourceID: logicalAlias, incarnationID: entry.identity.databaseIncarnation, partitionID: partitionID)
    }

    struct UserSnapshotWitness: Sendable {
        let snapshot: V2RealtimeJournalUserSnapshot
        /// Trusted local catalog role; never copied from an RPC body.
        let isAuthenticationSource: Bool
    }
    func userSnapshot(source: V2RealtimeJournalSource, userIDs: Set<UserID>, deviceIDs: [V2RealtimeJournalDeviceKey],
                      minimumPublishedThrough: Int64 = 0) async throws -> UserSnapshotWitness {
        let entry = try entry(logicalAlias: source.sourceID)
        guard source.incarnationID==entry.identity.databaseIncarnation, (0..<256).contains(source.partitionID) else {
            throw CatalogError.unknownSource
        }
        let users = try userIDs.map { user -> UUID in
            guard let uuid=user.uuidValue,
                  V2RealtimeTopicKey(kind: .userSync,id: uuid.uuidString.lowercased()).partitionID()==source.partitionID else {
                throw CatalogError.invalidConfiguration
            }
            return uuid
        }
        let snapshot = try await entry.store.userSnapshot(userIDs: users,deviceIDs: deviceIDs,
            partitionIDs: [source.partitionID],minimumPublishedThrough: [source.partitionID: minimumPublishedThrough])
        guard snapshot.identity==entry.identity else { throw CatalogError.identityChanged }
        return .init(snapshot: snapshot,isAuthenticationSource: entry.isAuthenticationSource)
    }

    struct SourceProof: Sendable {
        let identity: V2RealtimeJournalSourceIdentity
        let value: V2RealtimeJournalPartitionCut
        let lease: V2RealtimePartitionLease
        /// Conservative process-local deadline; never serialize as wall time.
        let validUntil: ContinuousClock.Instant
    }

    func sourceProofs(logicalAlias: String, partitionIDs: [Int]) async throws
        -> [Int: SourceProof] {
        let entry = try entry(logicalAlias: logicalAlias)
        let began = ContinuousClock.now
        GatewayJournalRecoveryCoordinator.record(.sourceProofQueries)
        GatewayJournalRecoveryCoordinator.record(.sourceProofPartitions, amount: UInt64(Set(partitionIDs).count))
        let proofs = try await entry.store.sourceProofs(partitionIDs: partitionIDs)
        var result: [Int: SourceProof] = [:]
        for proof in proofs {
            guard proof.identity == entry.identity else { throw CatalogError.identityChanged }
            let deadline = began + .seconds(proof.lease.remainingLeaseSeconds)
            if deadline > .now {
                result[proof.cut.partitionID] = .init(identity: proof.identity, value: proof.cut, lease: proof.lease, validUntil: deadline)
            }
        }
        return result
    }

}
