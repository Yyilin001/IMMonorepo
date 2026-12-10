import IMServerContracts
import Foundation

extension PostgresLiveActivityStore: LivePresenceLeaseManaging {}
extension InMemoryLivePresenceStore: LivePresenceLeaseManaging {}
