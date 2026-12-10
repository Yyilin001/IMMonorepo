import Foundation
import IMCore

/// 资料安全失效通知。
///
/// 只承载隐藏、停用或删除的版本下限，不触发后台资料补查。
/// 普通名称和头像变化由当前页面的作者资料订阅传递。
struct ClientProfileInvalidation: Equatable, Sendable {
    /// 资料发生变化的用户。
    let userID: UserID
    /// 触发本次失效的最小资料修订。
    let minimumRevision: ProfileRevision
    /// 用户当前资料状态。
    let state: ProfileState

    /// 从同步记录解码资料失效通知。
    ///
    /// - Parameter record: 投影类型为资料失效的同步记录。
    /// - Throws: 投影类型不符、载荷无法解码、修订或状态取值未知、用户标识非法时抛出
    ///   ``ClientProjectionError/invalidMessagePayload``。
    init(record: ClientSyncRecord) throws {
        guard record.projectionKind == "profile_invalidation" else {
            throw ClientProjectionError.invalidMessagePayload
        }
        let envelope = try ClientWirePayloadDecoder.decodePersonalPayload(record.payload)
        guard case .profileInvalidation(let wire)? = envelope.kind,
              let revision = ProfileRevision(rawValue: wire.minimumProfileRevision),
              let parsedState = RealtimeWirePrimitivesCodec.decode(profileState: wire.profileState),
              parsedState != .active,
              let parsedUserID = try? UserID(wireBytes: wire.userID)
        else { throw ClientProjectionError.invalidMessagePayload }
        userID = parsedUserID
        minimumRevision = revision
        state = parsedState
    }
}
