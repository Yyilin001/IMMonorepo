/// Room category; it does not establish membership authorization.
public enum ClientRoomKind: String, Codable, Equatable, Sendable {
    case group
    case direct
}
