import IMServerApplication
import Foundation
import IMServer
import IMServerInfrastructure

extension GatewayBackgroundWorkers {
    func startRealtimeWorkers(on workers: GatewayWorkerSupervisor) {
        let configuration = self.configuration
        let syncWakeCoalescer = self.syncWakeCoalescer

        if let forwardRuntime = durable?.delivery.forwardRuntime { _ = workers.start { await forwardRuntime.run() } }

        _ = workers.start {
            if configuration.syncWakeCoalescingEnabled {
                await syncWakeCoalescer.run()
            }
        }
    }
}
