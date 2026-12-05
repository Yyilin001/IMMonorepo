import IMServerApplication
import IMServerContracts
import IMServerHTTP
import HTTPTypes
import Testing
import Vapor
import VaporTesting

struct RecoverySchedulingMetricsRouteTests {
    @Test("recovery scheduling scrape avoids unrelated actor snapshots")
    func independentSchedulingScrape() async throws {
        try await withApp { app in
            let connections = SchedulingConnectionMetricsProbe()
            var value = RecoverySchedulingSnapshot()
            value.scans[.desired] = 128
            value.readyRejections[.permissionExpired] = 3
            let snapshot = value
            VaporMetricsRoutes.register(on: app, telemetry: PrometheusTelemetrySink(),
                connectionMetrics: connections, recoverySchedulingMetrics: { snapshot })
            try await app.testing { client in
                let response = try await client.send(.get, to: "metrics/recovery-scheduling")
                #expect(response.status == .ok)
                #expect(response.headers[.cacheControl] == "no-store, no-cache")
                #expect(response.headers[.contentType]?.contains("text/plain") == true)
                let body = try await response.body.string() ?? ""
                #expect(body.contains("im_gateway_recovery_scheduling_scan_entries_total{source=\"desired\"} 128\n"))
                #expect(body.contains("im_gateway_recovery_ready_rejections_total{reason=\"permission_expired\"} 3\n"))
                #expect(body.contains("im_gateway_recovery_ready_rejections_total{reason=\"generation_invalid\"} 0\n"))
                #expect(body.split(separator: "\n").filter { $0.hasPrefix("im_gateway_recovery_ready_rejections_total{") }.count == RecoveryReadyRejectionReason.allCases.count)
                #expect(!body.contains("im_gateway_active_connections"))
                #expect(await connections.calls == 0)
            }
        }
    }
}

private actor SchedulingConnectionMetricsProbe: ConnectionMetricsSource {
    private(set) var calls = 0
    func connectionMetricsSnapshot() -> ConnectionMetricsSnapshot {
        calls += 1
        return .init(activeDevices: 0, activeConnections: 0)
    }
}
