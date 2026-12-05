@testable import IMServerApplication
@testable import IMServerContracts
import Logging
@testable import IMServer
@testable import IMServerInfrastructure
import Testing

@Suite("服务端日志边界")
struct ServiceLoggingTests {
    @Test("默认日志级别为 info，显式级别必须有效")
    func validatesLogLevel() throws {
        #expect(try ServiceLogging.applicationLevel(environment: [:]) == .info)
        #expect(try ServiceLogging.applicationLevel(environment: ["IM_LOG_LEVEL": " DEBUG "]) == .debug)
        #expect(throws: ServiceLogging.ConfigurationError.invalidLevel) {
            try ServiceLogging.applicationLevel(environment: ["IM_LOG_LEVEL": "verbose"])
        }
        #expect(ServiceLogging.handler(label: "im.gateway", applicationLevel: .debug).logLevel == .debug)
        #expect(ServiceLogging.handler(label: "vapor", applicationLevel: .debug).logLevel == .info)
    }

    @Test("故障 metadata 保留类型和固定分类，但不调用异常描述")
    func omitsErrorDescription() {
        let secret = "postgres://operator:password@private-host/database"
        let metadata = SafeLogMetadata.workerFailure(
            SecretBearingError(secret: secret), worker: "projection"
        )
        let rendered = String(describing: metadata)
        #expect(metadata["stage"] == "background_worker")
        #expect(metadata["worker"] == "projection")
        #expect(metadata["error_code"] == "operation_failed")
        #expect(rendered.contains("SecretBearingError"))
        #expect(!rendered.contains(secret))

        let staged = StagedOperationalError(
            stage: "gateway_configuration", error: SecretBearingError(secret: secret)
        )
        let stagedMetadata = SafeLogMetadata.failure(staged, stage: "gateway_lifecycle")
        #expect(stagedMetadata["stage"] == "gateway_configuration")
        #expect(!String(describing: stagedMetadata).contains(secret))

        let configurationFailure = SafeLogMetadata.failure(
            GatewayRuntimeConfigurationError.invalid(secret), stage: "account_configuration"
        )
        #expect(configurationFailure["error_code"] == "invalid_configuration")
        #expect(!String(describing: configurationFailure).contains(secret))
        let missingConfiguration = SafeLogMetadata.failure(
            GatewayRuntimeConfigurationError.missing(secret), stage: "gateway_configuration"
        )
        #expect(missingConfiguration["error_code"] == "missing_configuration")
        #expect(!String(describing: missingConfiguration).contains(secret))
        #expect(SafeLogMetadata.drainTimeout(stage: "gateway_worker_shutdown")["error_code"] == "drain_timeout")

        // These concrete Infrastructure failures cross the existing dependency
        // boundary without importing Infrastructure into Application.
        let queueFull = SafeLogMetadata.failure(PhysicalDatabaseLoanFailure.queueFull, stage: "gateway_transport")
        let timedOut = SafeLogMetadata.failure(PhysicalDatabaseLoanFailure.timedOut, stage: "gateway_transport")
        #expect(queueFull["error_code"] == "database_loan_queue_full")
        #expect(timedOut["error_code"] == "database_loan_timed_out")
        let stagedLoan = StagedOperationalError(stage: "gateway_transport", error: PhysicalDatabaseLoanFailure.cancelled)
        #expect(SafeLogMetadata.failure(stagedLoan, stage: "cleanup")["error_code"] == "database_loan_cancelled")
        let classified = SafeLogMetadata.failure(SecretBearingClassifiedError(secret: secret), stage: "gateway_transport")
        #expect(classified["error_code"] == "database_loan_closed")
        #expect(!String(describing: classified).contains(secret))
    }
}

private struct SecretBearingError: Error, CustomStringConvertible {
    let secret: String
    var description: String { secret }
}

private struct SecretBearingClassifiedError: SafeOperationalErrorCodeProviding, CustomStringConvertible {
    let secret: String
    var safeOperationalErrorCode: SafeOperationalErrorCode { .databaseLoanClosed }
    var description: String { secret }
}
