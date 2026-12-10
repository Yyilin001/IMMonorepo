import IMServerApplication
import Foundation
import IMServer
import IMServerInfrastructure

extension GatewayBackgroundWorkers {
    func startRealtimeWorkers(on workers: GatewayWorkerSupervisor) {
        let syncWakeCoalescer = self.syncWakeCoalescer

        for forwardRuntime in durable?.delivery.forwardRuntimes ?? [] {
            _ = workers.start { await forwardRuntime.run() }
        }

        _ = workers.start {
            await syncWakeCoalescer.run()
        }
    }
}
