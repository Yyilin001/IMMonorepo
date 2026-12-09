import Foundation
import IMCore

public enum IdentifierUUIDError: Error, Equatable, Sendable {
    case invalidUUID(String)
}

public extension Identifier {
    /// 安全解析 UUID，替代运行期 `.uuidValue!` 强制解包。
    func requireUUID() throws -> UUID {
        guard let value = uuidValue else {
            throw IdentifierUUIDError.invalidUUID(rawValue)
        }
        return value
    }
}

public extension String {
    /// 安全解析 UUID 字符串，替代运行期 `UUID(uuidString:)!` 强制解包。
    func requireUUID() throws -> UUID {
        guard let value = UUID(uuidString: self) else {
            throw IdentifierUUIDError.invalidUUID(self)
        }
        return value
    }
}
