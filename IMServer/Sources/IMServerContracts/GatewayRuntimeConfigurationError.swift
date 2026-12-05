import Foundation

public enum GatewayRuntimeConfigurationError: Error, Equatable, Sendable {
    case missing(String)
    case invalid(String)
}
