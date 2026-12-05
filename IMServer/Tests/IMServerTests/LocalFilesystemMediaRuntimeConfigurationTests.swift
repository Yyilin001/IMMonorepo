@testable import IMServerContracts
import Foundation
@testable import IMServer
import Testing

@Suite("local filesystem media runtime configuration")
struct LocalFilesystemMediaRuntimeConfigurationTests {
    @Test("local media is opt-in and accepts only explicit filesystem settings")
    func explicitFilesystemConfiguration() throws {
        #expect(try LocalFilesystemMediaRuntimeConfiguration(environment: DictionaryRuntimeEnvironment([:])) == nil)

        let optionalConfiguration = try LocalFilesystemMediaRuntimeConfiguration(environment: DictionaryRuntimeEnvironment([
            "IM_LOCAL_MEDIA_MODE": "filesystem",
            "IM_LOCAL_MEDIA_UNSAFE_TEST_ONLY": "1",
            "IM_LOCAL_MEDIA_ROOT_DIRECTORY": "/var/lib/im-media",
            "IM_LOCAL_MEDIA_PUBLIC_BASE_URL": "https://localhost:8443",
            "IM_LOCAL_MEDIA_SIGNING_KEY_BASE64": Data(repeating: 1, count: 32).base64EncodedString(),
            "IM_LOCAL_MEDIA_MAXIMUM_BYTES": "1024",
        ]))
        let configuration = try #require(optionalConfiguration)
        #expect(configuration.rootDirectory.path == "/var/lib/im-media")
        #expect(configuration.publicBaseURL == URL(string: "https://localhost:8443"))
        #expect(configuration.maximumBytes == 1_024)
    }

    @Test("local media rejects an unsafe public target and undersized key")
    func invalidConfigurationIsRejected() {
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_LOCAL_MEDIA_UNSAFE_TEST_ONLY")) {
            _ = try LocalFilesystemMediaRuntimeConfiguration(environment: DictionaryRuntimeEnvironment([
                "IM_LOCAL_MEDIA_MODE": "filesystem",
            ]))
        }
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_LOCAL_MEDIA_*")) {
            _ = try LocalFilesystemMediaRuntimeConfiguration(environment: DictionaryRuntimeEnvironment([
                "IM_LOCAL_MEDIA_MODE": "filesystem",
                "IM_LOCAL_MEDIA_UNSAFE_TEST_ONLY": "1",
                "IM_LOCAL_MEDIA_ROOT_DIRECTORY": "/var/lib/im-media",
                "IM_LOCAL_MEDIA_PUBLIC_BASE_URL": "http://localhost:8443",
                "IM_LOCAL_MEDIA_SIGNING_KEY_BASE64": Data(repeating: 1, count: 8).base64EncodedString(),
                "IM_LOCAL_MEDIA_MAXIMUM_BYTES": "1024",
            ]))
        }
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_LOCAL_MEDIA_*")) {
            _ = try LocalFilesystemMediaRuntimeConfiguration(environment: DictionaryRuntimeEnvironment([
                "IM_LOCAL_MEDIA_MODE": "filesystem",
                "IM_LOCAL_MEDIA_UNSAFE_TEST_ONLY": "1",
                "IM_LOCAL_MEDIA_ROOT_DIRECTORY": "/var/lib/im-media",
                "IM_LOCAL_MEDIA_PUBLIC_BASE_URL": "https://media.example.com",
                "IM_LOCAL_MEDIA_SIGNING_KEY_BASE64": Data(repeating: 1, count: 32).base64EncodedString(),
                "IM_LOCAL_MEDIA_MAXIMUM_BYTES": "1024",
            ]))
        }
    }
    @Test("remote test media requires an exact explicit host and HTTPS")
    func remoteTestHostIsExplicit() throws {
        var values = [
            "IM_LOCAL_MEDIA_MODE": "filesystem",
            "IM_LOCAL_MEDIA_UNSAFE_TEST_ONLY": "1",
            "IM_LOCAL_MEDIA_ROOT_DIRECTORY": "/var/lib/im-media",
            "IM_LOCAL_MEDIA_PUBLIC_BASE_URL": "https://192.0.2.1",
            "IM_LOCAL_MEDIA_ALLOWED_TEST_HOST": "192.0.2.1",
            "IM_LOCAL_MEDIA_SIGNING_KEY_BASE64": Data(repeating: 1, count: 32).base64EncodedString(),
            "IM_LOCAL_MEDIA_MAXIMUM_BYTES": "1024",
        ]
        let optionalConfiguration = try LocalFilesystemMediaRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        let configuration = try #require(optionalConfiguration)
        #expect(configuration.publicBaseURL.absoluteString == "https://192.0.2.1")
        for invalidURL in ["https://192.0.2.2", "http://192.0.2.1", "https://user:password@192.0.2.1", "https://192.0.2.1?token=value", "https://192.0.2.1#fragment"] {
            values["IM_LOCAL_MEDIA_PUBLIC_BASE_URL"] = invalidURL
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_LOCAL_MEDIA_*")) {
                _ = try LocalFilesystemMediaRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
        values["IM_LOCAL_MEDIA_PUBLIC_BASE_URL"] = "https://192.0.2.1"
        values.removeValue(forKey: "IM_LOCAL_MEDIA_ALLOWED_TEST_HOST")
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_LOCAL_MEDIA_*")) {
            _ = try LocalFilesystemMediaRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

}
