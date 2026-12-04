import Logging
import Testing
@testable import IMV2ServerApp

struct GatewayMaintenanceStepTests {
    enum Failure: Error { case store }

    @Test func storageFailureDoesNotAbortLaterSteps() async throws {
        let logger = Logger(label: "gateway.maintenance.test")
        let first: Int? = try await maintenanceStep("first", logger: logger) { throw Failure.store }
        let second = try await maintenanceStep("second", logger: logger) { 17 }
        #expect(first == nil && second == 17)
    }

    @Test func cancellationPropagatesAndPreventsAnotherDatabaseOperation() async {
        let logger = Logger(label: "gateway.maintenance.test")
        let task = Task {
            await #expect(throws: CancellationError.self) {
                try await maintenanceStep("first", logger: logger) { throw CancellationError() }
            }
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: CancellationError.self) {
                try await maintenanceStep("second", logger: logger) { Issue.record("cancelled step reached storage") }
            }
        }
        await task.value
    }
}
