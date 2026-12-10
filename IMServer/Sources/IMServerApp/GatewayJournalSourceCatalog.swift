import Foundation
import FluentKit
import IMCore
import IMActorContracts
import IMServerContracts
import IMServerInfrastructure

/// Trusted configuration binds logical service-authorized shard aliases to a
/// physical database's persistent identity. Wire sourceID remains that logical
/// alias; the URL and process incarnation never become database identity.
struct GatewayJournalSourceCatalog: Sendable {
    struct Entry: Sendable {
        let identity: RealtimeJournalSourceIdentity
        let store: PostgresRealtimeChangeJournalStore
        let isAuthenticationSource: Bool
    }
    struct SourceDescriptor: Sendable {
        let logicalAliases: Set<String>
        let database: any Database
        let schema: String
        let isAuthenticationSource: Bool
    }
    enum CatalogError: Error, Equatable, Sendable {
        case invalidConfiguration, unknownSource, identityChanged, sourceNotReady
    }
    let logicalAliases: Set<String>
    let canonicalAlias: String
    private let entriesByAlias: [String: Entry]
    private let physicalAliasGroups: [String: Set<String>]

    var authenticationAliases: Set<String> {
        Set(entriesByAlias.compactMap { $0.value.isAuthenticationSource ? $0.key : nil })
    }

    static func load(logicalAliases: Set<String>, database: any Database, schema: String,
                     isAuthenticationSource: Bool) async throws -> Self {
        try await load(sources: [
            .init(
                logicalAliases: logicalAliases,
                database: database,
                schema: schema,
                isAuthenticationSource: isAuthenticationSource
            )
        ])
    }

    static func load(sources: [SourceDescriptor]) async throws -> Self {
        guard !sources.isEmpty else { throw CatalogError.invalidConfiguration }
        var allAliases: Set<String> = []
        var entriesByAlias: [String: Entry] = [:]
        var physicalAliasGroups: [String: Set<String>] = [:]
        var authenticationCanonicalAlias: String?
        for source in sources {
            guard let groupCanonical = source.logicalAliases.min(),
                  source.logicalAliases.allSatisfy({ alias in
                      alias.utf8.count <= 128 && alias.range(of: "^[A-Za-z0-9_.:-]+$", options: .regularExpression) != nil
                  }) else { throw CatalogError.invalidConfiguration }
            for alias in source.logicalAliases {
                guard allAliases.insert(alias).inserted else { throw CatalogError.invalidConfiguration }
            }
            guard allAliases.count <= 256 else { throw CatalogError.invalidConfiguration }
            try await RealtimeJournalSchemaReadiness.verify(database: source.database, schema: source.schema)
            let store = try PostgresRealtimeChangeJournalStore(database: source.database, schema: source.schema)
            let entry = Entry(
                identity: try await store.sourceIdentity(),
                store: store,
                isAuthenticationSource: source.isAuthenticationSource
            )
            for alias in source.logicalAliases {
                entriesByAlias[alias] = entry
            }
            physicalAliasGroups[groupCanonical] = source.logicalAliases
            if source.isAuthenticationSource, authenticationCanonicalAlias == nil {
                authenticationCanonicalAlias = groupCanonical
            }
        }
        guard let canonicalAlias = authenticationCanonicalAlias ?? allAliases.min() else {
            throw CatalogError.invalidConfiguration
        }
        return Self(
            logicalAliases: allAliases,
            canonicalAlias: canonicalAlias,
            entriesByAlias: entriesByAlias,
            physicalAliasGroups: physicalAliasGroups
        )
    }

    func entry(logicalAlias: String) throws -> Entry {
        guard let entry = entriesByAlias[logicalAlias] else { throw CatalogError.unknownSource }
        return entry
    }

    func authorizedAliases(for alias: String) throws -> Set<String> {
        guard logicalAliases.contains(alias) else { throw CatalogError.unknownSource }
        guard let group = physicalAliasGroups[alias] else { throw CatalogError.invalidConfiguration }
        return group
    }
    func source(logicalAlias: String, partitionID: Int) throws -> RealtimeJournalSource {
        guard (0..<256).contains(partitionID) else { throw CatalogError.invalidConfiguration }
        let entry = try entry(logicalAlias: logicalAlias)
        return .init(sourceID: logicalAlias, incarnationID: entry.identity.databaseIncarnation, partitionID: partitionID)
    }

    struct UserSnapshotWitness: Sendable {
        let snapshot: RealtimeJournalUserSnapshot
        /// Trusted local catalog role; never copied from an RPC body.
        let isAuthenticationSource: Bool
    }
    func userSnapshot(source: RealtimeJournalSource, userIDs: Set<UserID>, deviceIDs: [RealtimeJournalDeviceKey],
                      minimumPublishedThrough: Int64 = 0) async throws -> UserSnapshotWitness {
        let entry = try entry(logicalAlias: source.sourceID)
        guard source.incarnationID==entry.identity.databaseIncarnation, (0..<256).contains(source.partitionID) else {
            throw CatalogError.unknownSource
        }
        let users = try userIDs.map { user -> UUID in
            guard let uuid=user.uuidValue,
                  RealtimeTopicKey(kind: .userSync,id: uuid.uuidString.lowercased()).partitionID()==source.partitionID else {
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
        let identity: RealtimeJournalSourceIdentity
        let value: RealtimeJournalPartitionCut
        let lease: RealtimePartitionLease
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
