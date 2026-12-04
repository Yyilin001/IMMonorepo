import IMV2ServerApplication
import IMV2ServerContracts
import Foundation
import Logging
import IMV2Server
import IMV2ServerInfrastructure
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main
enum IMV2ServerApp {
    static func main() async {
        #if VolatileSendBenchmark
        if CommandLine.arguments.dropFirst().elementsEqual(["--volatile-send-benchmark-contract"]) {
            print("volatile-direct-v1")
            return
        }
        guard ProcessInfo.processInfo.environment["IMV2_BENCHMARK_ONLY"] == "volatile-direct-v1" else {
            FileHandle.standardError.write(Data("Benchmark-only executable; refusing normal service startup.\n".utf8))
            exit(EXIT_FAILURE)
        }
        #endif
        do { try V2ServiceLogging.bootstrap() }
        catch {
            FileHandle.standardError.write(Data("Invalid IM_V2_LOG_LEVEL; expected a swift-log level.\n".utf8))
            exit(EXIT_FAILURE)
        }
        let logger = Logger(label: "imv2.gateway")
        do {
            try await withLogger(logger) { scopedLogger in
                try await GatewayRuntime.run(logger: scopedLogger)
            }
        } catch {
            logger.error("IM V2 gateway startup or shutdown failed", metadata:
                V2SafeLogMetadata.failure(error, stage: "gateway_lifecycle"))
            exit(EXIT_FAILURE)
        }
    }
}
