import Foundation
import IMActorCluster
import IMActorContracts
import IMServerGateway
import Synchronization
import Testing

@Suite("ProcessMemoryPressureGuard and Dynamic Discovery")
struct MemoryPressureAndDynamicDiscoveryTests {
    @Test("RSS pressure guard scales linearly in soft zone and sheds at hard threshold")
    func memoryPressureGuardThresholds() {
        let reading = Mutex<ProcessMemoryReading?>(.init(usedBytes: 500, limitBytes: 1_000))
        let guardMonitor = ProcessMemoryPressureGuard(
            softRatio: 0.75,
            hardRatio: 0.88,
            refreshIntervalMilliseconds: 0
        ) {
            reading.withLock { $0 }
        }

        // Below softRatio (50% < 75%) -> 1000‰
        #expect(guardMonitor.refreshNow() == 1_000)

        // Exactly at softRatio (75%) -> 1000‰
        reading.withLock { $0 = .init(usedBytes: 750, limitBytes: 1_000) }
        #expect(guardMonitor.refreshNow() == 1_000)

        // Midpoint of [75%, 88%] (~81.5%) -> ~575‰
        reading.withLock { $0 = .init(usedBytes: 815, limitBytes: 1_000) }
        let mid = guardMonitor.refreshNow()
        #expect((500...650).contains(mid))

        // At hardRatio (88%) -> 0‰ (hard shed)
        reading.withLock { $0 = .init(usedBytes: 880, limitBytes: 1_000) }
        #expect(guardMonitor.refreshNow() == 0)

        // Recovery back below softRatio (60%) -> 1000‰
        reading.withLock { $0 = .init(usedBytes: 600, limitBytes: 1_000) }
        #expect(guardMonitor.refreshNow() == 1_000)
    }

    @Test("GatewaySendCapacity publishes memory_pressure_admit_permille in metricsSnapshot")
    func gatewaySendCapacityExposesMemoryPressureMetric() {
        let reading = Mutex<ProcessMemoryReading?>(.init(usedBytes: 900, limitBytes: 1_000))
        let guardMonitor = ProcessMemoryPressureGuard(
            softRatio: 0.75,
            hardRatio: 0.88,
            refreshIntervalMilliseconds: 0
        ) {
            reading.withLock { $0 }
        }
        let capacity = GatewaySendCapacity(
            maximumBytes: 1_048_576,
            maximumRequests: 64,
            workers: 2,
            memoryPressure: guardMonitor
        )
        let snapshot = capacity.metricsSnapshot()
        #expect(snapshot.capacity["memory_pressure_admit_permille"] == 0)

        reading.withLock { $0 = .init(usedBytes: 400, limitBytes: 1_000) }
        _ = guardMonitor.refreshNow()
        #expect(capacity.metricsSnapshot().capacity["memory_pressure_admit_permille"] == 1_000)
    }

    @Test("RoomDiscoveryConfiguration accepts dynamic peerProvider")
    func roomDiscoveryConfigurationSupportsPeerProvider() async throws {
        let peer = try RoomDiscoveryPeer(
            hostID: ActorHostID(uuid: UUID()),
            serviceID: try ActorServiceID("room-core"),
            address: "127.0.0.1",
            port: 9101,
            accessibleShardIDs: ["rooms-0"],
            maximumRooms: 1_000
        )
        let config = try RoomDiscoveryConfiguration(
            peers: [peer],
            peerProvider: { [peer] }
        )
        #expect(config.peerProvider != nil)
        let fetched = try await config.peerProvider?()
        #expect(fetched == [peer])
    }
}
