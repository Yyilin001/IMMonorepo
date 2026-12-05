import Foundation

public protocol RuntimeEnvironment: Sendable {
    func value(for key: String) -> String?
}
