import IMServerApplication
import IMServerContracts
/// PostgreSQL stores already implement the atomic operation and recovery contract.
/// Conformance changes only their dependency surface; it adds no transaction.
extension PostgresDirectMessagingStore: DirectRoomBootstrapExecuting {}
extension PostgresGroupMessagingStore: GroupRoomBootstrapExecuting {}
