import Foundation
import IMCore
import IMServerContracts

/// Operation receipts require a positive, PostgreSQL-representable timestamp.
/// Preserve the caller's business error and the existing truncation convention.
func persistenceMilliseconds(_ date: Date, invalid: any Error) throws -> UInt64 {
    guard postgresTimestampCanEncode(date) else { throw invalid }
    return try positiveMilliseconds(date, invalid: invalid)
}

/// Some operation response clocks require only the protocol range, not SQL storage.
func positiveMilliseconds(_ date: Date, invalid: any Error) throws -> UInt64 {
    let value = date.timeIntervalSince1970 * 1_000
    guard value.isFinite, value > 0, value < Double(Int64.max) else { throw invalid }
    return UInt64(try gatewayMilliseconds(date))
}

func persistenceUnsigned(_ value: Int64, invalid: any Error) throws -> UInt64 {
    guard value >= 0 else { throw invalid }
    return UInt64(value)
}

func encodePersistenceJSON<Value: Encodable>(_ value: Value) throws -> String {
    String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
}

func decodePersistenceJSON<Value: Decodable>(_ type: Value.Type, from value: String) throws -> Value {
    try JSONDecoder().decode(type, from: Data(value.utf8))
}

func persistenceUUID<Tag>(_ identifier: Identifier<Tag>, invalid: any Error) throws -> UUID where Tag: IdentifierTag {
    guard let value = UUID(uuidString: identifier.rawValue) else { throw invalid }
    return value
}

func persistenceSigned(_ value: UInt64, invalid: any Error) throws -> Int64 {
    guard let value = Int64(exactly: value) else { throw invalid }
    return value
}
