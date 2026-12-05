import Foundation
import GRDB
import IMCore

/// Local connection contribution only; this never claims account-wide server commitment.
public struct LocalPublicationPolicy:Equatable,Sendable {
    public let allowsOnlinePresence:Bool
    public let allowsTypingIndicators:Bool
}
extension GRDBLocalSyncStore {
    static func localPublicationPolicy(db:Database) throws -> LocalPublicationPolicy {
        var online=true,typing=true
        if let snapshot=try accountPreferenceAuthority(kind:.liveActivityPreference,db:db),case .liveActivity(let o,let t)=snapshot.value {online=o;typing=t}
        for row in try Row.fetchAll(db,sql:"SELECT patch FROM account_preference_intents WHERE preference_kind='liveActivityPreference' AND work_id IS NULL AND state IN ('ready','paused')") {
            if case .liveActivity(let o,let t)=try JSONDecoder().decode(AccountPreferencePatch.self,from:row["patch"]) {if o==false {online=false};if t==false {typing=false}}
        }
        for row in try Row.fetchAll(db,sql:"SELECT s.command FROM account_preference_operations s JOIN operation_work w USING(work_id) WHERE preference_kind='liveActivityPreference' AND w.scheduling_state<>'finished'") {
            let command=try JSONDecoder().decode(AccountPreferenceCommand.self,from:row["command"])
            if case .liveActivity(let o,let t)=command.value {online=online && o;typing=typing && t}
        }
        return .init(allowsOnlinePresence:online,allowsTypingIndicators:typing)
    }
    public func localPublicationPolicy() throws -> LocalPublicationPolicy {try databasePool.read {try Self.localPublicationPolicy(db:$0)}}
    public nonisolated func publicationPolicyUpdates() -> AsyncThrowingStream<LocalPublicationPolicy,any Error> {
        return databasePool.values {try Self.localPublicationPolicy(db:$0)}
    }
}
