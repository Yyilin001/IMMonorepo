import IMServerApplication
import IMServerInfrastructure

/// Both ordinary uploads and forwarded copies use this checked composition.
public enum ResourceScannerAssembly {
    public static func build(configuration: ResourceRuntimeConfiguration) async throws -> any ResourceScanner {
        switch configuration.scanner {
        case .integrityOnly:
            return IntegrityOnlyResourceScanner(maximumBytes: configuration.maximumBytes)
        case .unsafeLocalFixture:
            return LocalResourceScanner()
        case .clamAV(let executable, let databaseDirectory):
            let scanner = try ClamAVResourceScanner(executable: executable, databaseDirectory: databaseDirectory,
                maximumBytes: configuration.maximumBytes)
            try await scanner.verifyReadiness()
            return scanner
        }
    }
}
