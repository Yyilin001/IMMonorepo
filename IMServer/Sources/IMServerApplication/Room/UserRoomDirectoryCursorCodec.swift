import IMServerContracts
import Crypto
import Foundation
import IMCore

/// 游标只证明扫描位置，不能证明成员资格；每一页都要重新校验授权。
public struct UserRoomDirectoryCursorCodec: Sendable {
    private let key: SymmetricKey
    public static let maximumBytes = 2048

    public init(key: Data) throws {
        guard key.count >= 32 else { throw RoomRecoveryReadError.invalidRequest }
        self.key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(
            for: Data("im-user-room-directory-v1".utf8), using: SymmetricKey(data: key))))
    }

    public func encode(userID: UserID, topologyGeneration: String, after: RoomID?) throws -> String {
        guard userID.uuidValue != nil, !topologyGeneration.isEmpty, topologyGeneration.utf8.count <= 128,
              after == nil || after?.uuidValue != nil
        else { throw RoomRecoveryReadError.invalidCursor }
        let payload = try JSONEncoder().encode(Payload(version: 1, userID: userID.rawValue,
            topology: topologyGeneration, storeIndex: 0, after: after?.rawValue))
        let signature = Data(HMAC<SHA256>.authenticationCode(for: payload, using: key))
        let result = payload.base64EncodedString() + "." + signature.base64EncodedString()
        guard result.utf8.count <= Self.maximumBytes else { throw RoomRecoveryReadError.invalidCursor }
        return result
    }

    public func decode(_ cursor: String, userID: UserID) throws -> Position {
        guard !cursor.isEmpty, cursor.utf8.count <= Self.maximumBytes else { throw RoomRecoveryReadError.invalidCursor }
        let components = cursor.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 2, let payload = Data(base64Encoded: String(components[0])),
              let signature = Data(base64Encoded: String(components[1])),
              HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: payload, using: key),
              let value = try? JSONDecoder().decode(Payload.self, from: payload), value.version == 1,
              let encodedUser = try? UserID(value.userID), encodedUser == userID
        else { throw RoomRecoveryReadError.invalidCursor }
        guard !value.topology.isEmpty, value.topology.utf8.count <= 128 else { throw RoomRecoveryReadError.invalidCursor }
        guard value.storeIndex == 0 else { throw RoomRecoveryReadError.invalidCursor }
        let after: RoomID?
        if let raw = value.after {
            guard let parsed = try? RoomID(raw), parsed.uuidValue != nil else { throw RoomRecoveryReadError.invalidCursor }
            after = parsed
        } else { after = nil }
        return .init(after: after, topologyGeneration: value.topology)
    }

    public struct Position: Equatable, Sendable {
        public let after: RoomID?
        public let topologyGeneration: String
    }

    private struct Payload: Codable {
        let version: Int
        let userID: String
        let topology: String
        let storeIndex: Int
        let after: String?
    }
}
