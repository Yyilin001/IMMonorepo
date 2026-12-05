import Foundation
import IMCore
import Testing
@testable import IMServerApplication
@testable import IMServerInfrastructure

@Suite(.serialized)
struct PublicProfileSnapshotCacheTests {
    @Test("concurrent viewers share one immutable content load; new revision reads independently")
    func coalescingAndVersions() async throws {
        let loader = SnapshotLoader(), key = PublicProfileSnapshotKey(userID: UUID(), revision: 1)
        let cache = PublicProfileSnapshotCache(load: loader.load)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    let values = try await cache.read([key], deadline: .now + .seconds(5))
                    #expect(values[key]?.displayName == "Version 1")
                }
            }
            try await group.waitForAll()
        }
        #expect(await loader.calls == 1)
        _ = try await cache.read([key], deadline: .now + .seconds(5))
        #expect(await loader.calls == 1)
        let newer = PublicProfileSnapshotKey(userID: key.userID, revision: 2)
        let values = try await cache.read([newer], deadline: .now + .seconds(5))
        #expect(values[newer]?.displayName == "Version 2")
        #expect(await loader.calls == 2)
        await cache.close()
    }

    @Test("a loader cannot poison another author's cache entry")
    func rejectsWrongIdentity() async throws {
        let key = PublicProfileSnapshotKey(userID: UUID(), revision: 1)
        let cache = PublicProfileSnapshotCache { _, _ in
            [key: try .init(userID: .init(uuid: UUID()), handle: .init("author"), displayName: "Wrong", accountKind: .regular)]
        }
        await #expect(throws: ProfileControlBatchError.corruptResult) { _ = try await cache.read([key], deadline: .now + .seconds(5)) }
        #expect(await cache.originBatches == 1)
        await cache.close()
    }
}

private actor SnapshotLoader {
    var calls = 0
    func load(_ keys: [PublicProfileSnapshotKey], deadline: ContinuousClock.Instant) async throws -> [PublicProfileSnapshotKey: PublicIdentity] {
        calls += 1
        try await Task.sleep(for: .milliseconds(10))
        return try Dictionary(uniqueKeysWithValues: keys.map { key in
            (key, try PublicIdentity(userID: .init(uuid: key.userID), handle: .init("author"), displayName: "Version \(key.revision)", accountKind: .regular))
        })
    }
}
