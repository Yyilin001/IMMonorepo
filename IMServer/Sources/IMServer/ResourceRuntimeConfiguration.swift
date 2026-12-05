import Foundation
import IMServerApplication
import IMServerContracts

/// Shared resource edge settings; storage provider configuration is parsed separately.
public struct ResourceRuntimeConfiguration: Sendable {
    public enum Scanner: Sendable, Equatable {
        case unsafeLocalFixture
        case integrityOnly
        case clamAV(executable: URL, databaseDirectory: URL)
    }
    public let rootDirectory: URL
    public let publicBaseURL: URL
    public let signingKey: Data
    public let maximumBytes: Int64
    public let scanner: Scanner

    public init?(environment: any RuntimeEnvironment) throws {
        guard let mode = environment.value(for: "IM_RESOURCE_MODE") else {
            guard let local = try LocalFilesystemMediaRuntimeConfiguration(environment: environment) else { return nil }
            rootDirectory = local.rootDirectory; publicBaseURL = local.publicBaseURL
            signingKey = local.signingKey; maximumBytes = local.maximumBytes
            scanner = .unsafeLocalFixture
            return
        }
        guard mode == "enabled", environment.value(for: "IM_LOCAL_MEDIA_MODE") == nil,
              environment.value(for: "IM_RESOURCE_STORAGE_BINDINGS_JSON") != nil,
              let directory = environment.value(for: "IM_RESOURCE_WORK_DIRECTORY"), directory.hasPrefix("/"),
              let rawURL = environment.value(for: "IM_RESOURCE_PUBLIC_BASE_URL"), let url = URL(string: rawURL),
              url.scheme == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              let encoded = environment.value(for: "IM_RESOURCE_SIGNING_KEY_BASE64"),
              let key = Data(base64Encoded: encoded), key.count == 32,
              let rawMaximum = environment.value(for: "IM_RESOURCE_MAXIMUM_BYTES"),
              let maximum = Int64(rawMaximum), maximum > 0, maximum <= 256 * 1_024 * 1_024
        else { throw ResourceProviderError.configurationInvalid }
        rootDirectory = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        publicBaseURL = url; signingKey = key; maximumBytes = maximum
        switch environment.value(for: "IM_RESOURCE_SCANNER") {
        case "disabled":
            scanner = .integrityOnly
        case "clamav":
            guard let executable = environment.value(for: "IM_RESOURCE_CLAMSCAN_EXECUTABLE"), executable.hasPrefix("/"),
                  let database = environment.value(for: "IM_RESOURCE_CLAMAV_DATABASE_DIRECTORY"), database.hasPrefix("/")
            else { throw ResourceProviderError.configurationInvalid }
            scanner = .clamAV(executable: URL(fileURLWithPath: executable), databaseDirectory: URL(fileURLWithPath: database, isDirectory: true))
        default:
            throw ResourceProviderError.configurationInvalid
        }
    }
}
