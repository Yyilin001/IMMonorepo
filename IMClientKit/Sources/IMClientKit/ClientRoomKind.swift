/// Room category; it does not establish membership authorization.
public enum ClientRoomKind: String, Equatable, Sendable {
    case group
    case direct
}
