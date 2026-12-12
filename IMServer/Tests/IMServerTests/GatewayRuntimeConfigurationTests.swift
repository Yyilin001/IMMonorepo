@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServer
@testable import IMServerInfrastructure
import Testing
import NIOCore

struct GatewayRuntimeConfigurationTests {
    @Test("the gateway uses the same message limit as offline clients")
    func messageTextLimit() throws {
        let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(runtimeValues))
        #expect(configuration.messageLimits == .standard)
        #expect(configuration.messageLimits.maxUTF8Bytes == 4_096)
    }

    @Test("TCP loop budget is explicit per process and leaves database budgets unchanged")
    func tcpEventLoopBudget() throws {
        var values = runtimeValues
        let defaults = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(defaults.allocatedCPUCount <= max(1, System.coreCount))
        #expect(defaults.tcpEventLoopThreads == min(256, max(1, defaults.allocatedCPUCount - 1)))
        values["IM_TCP_EVENT_LOOP_THREADS"] = "2"
        let configured = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(configured.tcpEventLoopThreads == 2)
        #expect(configured.databasePolicy.eventLoopThreads == defaults.databasePolicy.eventLoopThreads)
        #expect(configured.databaseWorkloadPoolBudget == defaults.databaseWorkloadPoolBudget)
        for invalid in ["0", "-1", "257", "invalid"] {
            values["IM_TCP_EVENT_LOOP_THREADS"] = invalid
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_TCP_EVENT_LOOP_THREADS")) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
    }

    @Test("Linux CPU affinity uses the effective CPU mask")
    func linuxProcessAffinityCPUs() {
        #expect(GatewayRuntimeConfiguration.linuxAffinityCPUCount("Name:\tcore\nCpus_allowed:\t00000002,00000081\nCpus_allowed_list:\t0,7,33\n") == 3)
        for status in ["Cpus_allowed_list:\t0-11", "Cpus_allowed:\t0,00000000", "Cpus_allowed:\tbad-g"] {
            #expect(GatewayRuntimeConfiguration.linuxAffinityCPUCount(status) == nil)
        }
    }

    @Test("connection send window defaults to 100 and accepts explicit smaller limits")
    func messageSendConnectionWindow() throws {
        let key = "IM_MESSAGE_SEND_MAX_IN_FLIGHT_PER_CONNECTION"
        var values = runtimeValues
        for (raw, expected) in [(nil, 100), ("4", 4), ("100", 100)] {
            values[key] = raw
            let config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            #expect(config.messageSendMaximumInFlightPerConnection == expected)
        }
        for invalid in ["0", "101", "invalid"] {
            values[key] = invalid
            #expect(throws: GatewayRuntimeConfigurationError.invalid(key)) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
    }

    @Test("process message request capacity is independent of payload and per-connection limits")
    func messageSendProcessCountBudget() throws {
        var values = runtimeValues
        let defaults = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(values), allocatedCPUCount: 3)
        #expect(defaults.messageSendMaximumInFlightProcess == 576)
        values["IM_MESSAGE_SEND_MAX_IN_FLIGHT_PROCESS"] = "2"
        let configured = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(configured.messageSendMaximumInFlightProcess == 2)
        #expect(configured.messageSendMaximumInFlightPerConnection == defaults.messageSendMaximumInFlightPerConnection)
        #expect(configured.messageSendMaximumInFlightBytesProcess == defaults.messageSendMaximumInFlightBytesProcess)
        for invalid in ["0", "-1", "1048577", "invalid"] {
            values["IM_MESSAGE_SEND_MAX_IN_FLIGHT_PROCESS"] = invalid
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_MESSAGE_SEND_MAX_IN_FLIGHT_PROCESS")) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
    }

    @Test("automatic CPU budgets reserve a control loop and honor the per-loop connection ceiling",
          arguments: [1, 3, 6, 24])
    func automaticCPUSizing(cpus: Int) throws {
        var values = runtimeValues
        values["IM_DATABASE_EVENT_LOOP_THREADS"] = nil
        values["IM_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP"] = nil
        values["IM_DATABASE_PROJECTION_CONNECTIONS_PER_EVENT_LOOP"] = "2"
        values["IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP"] = "11"
        values["IM_USER_PROJECTION_CONCURRENCY"] = "1"
        values["IM_FOREGROUND_CONTROL_WRITE_DATABASE_WORK_LIMIT"] = "0"
        values["IM_INTERACTIVE_READ_DATABASE_WORK_LIMIT"] = "2"
        values["IM_SYNC_DATABASE_WORK_LIMIT"] = "1"
        let config = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(values), allocatedCPUCount: cpus)
        try config.requirePersistentMessageWritePool()
        #expect(config.allocatedCPUCount == cpus)
        #expect(config.tcpEventLoopThreads == max(1, cpus - 1))
        #expect(config.databasePolicy.eventLoopThreads == min(8, max(1, cpus - 2)))
        #expect(config.databaseNonMessagePoolEventLoopThreads == 1)
        #expect(config.databaseWorkloadPoolBudget.messageWriteConnectionsPerEventLoop == (cpus < 4 ? 1 : 2))
    }

    @Test("persistent message workers require an explicit write budget")
    func persistentMessageWritePoolRequired() throws {
        var values = runtimeValues
        var config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(throws: GatewayRuntimeConfigurationError.missing("IM_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP")) {
            try config.requirePersistentMessageWritePool()
        }
        values["IM_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP"] = "1"
        values["IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP"] = "9"
        config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        try config.requirePersistentMessageWritePool()
    }

    @Test("online room coverage limits are independent of socket admission")
    func onlineDeliveryCapacity() throws {
        var values = runtimeValues
        values["IM_MAX_CONNECTIONS"] = "1"
        var config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(config.onlineDeliveryMaximumRooms == 65_536)
        #expect(config.onlineDeliveryMaximumRelations == 262_144)
        values["IM_ONLINE_DELIVERY_MAX_ROOMS"] = "300"
        values["IM_ONLINE_DELIVERY_MAX_RELATIONS"] = "900"
        config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(config.maximumConnections == 1)
        #expect(config.onlineDeliveryMaximumRooms == 300)
        #expect(config.onlineDeliveryMaximumRelations == 900)
        for key in ["IM_ONLINE_DELIVERY_MAX_ROOMS", "IM_ONLINE_DELIVERY_MAX_RELATIONS"] {
            for invalid in ["0", "-1", "1000001", "invalid"] {
                var invalidValues = values
                invalidValues[key] = invalid
                #expect(throws: GatewayRuntimeConfigurationError.invalid(key)) {
                    _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(invalidValues))
                }
            }
        }
    }

    @Test("durable scheduling retains only pending request limits", arguments: [288, 16])
    func durableOwnerSchedulingConfiguration(pending: Int) throws {
        var environment = runtimeValues
        environment["IM_FOREGROUND_WRITE_DATABASE_WORK_MAX_QUEUED"] = String(pending)
        let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(environment))
        let durable = configuration.durableSendSchedulingConfiguration()
        #expect(durable.maximumPendingRequests == pending)
    }

    @Test("Gateway frame configuration respects the wire length range")
    func framePayloadWireRange() throws {
        for limit in [-1, Int(UInt32.max) + 1, Int.max] {
            var environment = runtimeValues
            environment["IM_MAX_FRAME_BYTES"] = String(limit)
            #expect(throws: FrameCodecError.invalidLimits) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(environment))
            }
        }
        for limit in [0, 65_536, Int(UInt32.max)] {
            var environment = runtimeValues
            environment["IM_MAX_FRAME_BYTES"] = String(limit)
            let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(environment))
            #expect(configuration.frameLimits.maximumPayloadBytes == limit)
        }
    }

    @Test("Idle timeout must be exactly representable by the NIO nanosecond timer")
    func idleTimeoutNanosecondsBoundary() throws {
        let maximum = Int(Int64.max / 1_000_000)
        for value in [0, -1, maximum + 1, Int.max] {
            var environment = runtimeValues
            environment["IM_IDLE_TIMEOUT_MS"] = String(value)
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_IDLE_TIMEOUT_MS")) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(environment))
            }
        }
        for value in [1, 60_000, maximum] {
            var environment = runtimeValues
            environment["IM_IDLE_TIMEOUT_MS"] = String(value)
            #expect(try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(environment)).idleTimeoutMilliseconds == value)
        }
    }

    @Test("frame compression is opt-in and bounded by the frame policy")
    func validatesFrameCompressionPolicy() throws {
        let defaults = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(runtimeValues)
        )
        #expect(defaults.frameCompression == nil)
        #expect(defaults.frameCompressionThresholdBytes == 1_024)
        #expect(defaults.frameCompressionMaximumExpansionRatio == 64)

        var enabled = runtimeValues
        enabled["IM_FRAME_COMPRESSION"] = "zlib"
        enabled["IM_FRAME_COMPRESSION_THRESHOLD_BYTES"] = "2048"
        enabled["IM_FRAME_COMPRESSION_MAX_EXPANSION_RATIO"] = "32"
        let configured = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(enabled)
        )
        #expect(configured.frameCompression == .zlib)
        #expect(configured.frameCompressionThresholdBytes == 2_048)
        #expect(configured.frameCompressionMaximumExpansionRatio == 32)

        var oversizedThreshold = enabled
        oversizedThreshold["IM_FRAME_COMPRESSION_THRESHOLD_BYTES"] = "65537"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_FRAME_COMPRESSION_THRESHOLD_BYTES"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(oversizedThreshold)
            )
        }
    }

    @Test("read receipt batching has bounded pending work")
    func validatesReadReceiptBatchingPolicy() throws {
        let defaults = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(runtimeValues)
        )
        #expect(defaults.readReceiptBatchSize == 32)
        #expect(defaults.readReceiptBatchMaximumDelayMilliseconds == 2)
        #expect(defaults.readReceiptBatchMaximumInFlightBatches == 8)
        #expect(
            defaults.readReceiptBatchMaximumPendingRequests ==
                defaults.foregroundWriteDatabaseWorkMaximumQueued
        )

        var configured = runtimeValues
        configured["IM_READ_RECEIPT_BATCH_SIZE"] = "64"
        configured["IM_READ_RECEIPT_BATCH_MAX_DELAY_MS"] = "4"
        configured["IM_READ_RECEIPT_BATCH_MAX_IN_FLIGHT"] = "6"
        configured["IM_READ_RECEIPT_BATCH_MAX_PENDING_REQUESTS"] = "4096"
        let parsed = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(configured)
        )
        #expect(parsed.readReceiptBatchSize == 64)
        #expect(parsed.readReceiptBatchMaximumDelayMilliseconds == 4)
        #expect(parsed.readReceiptBatchMaximumInFlightBatches == 6)
        #expect(parsed.readReceiptBatchMaximumPendingRequests == 4_096)

        var invalidReceiptBatch = runtimeValues
        invalidReceiptBatch["IM_READ_RECEIPT_BATCH_SIZE"] = "129"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_READ_RECEIPT_BATCH_SIZE"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(invalidReceiptBatch)
            )
        }

        var invalidReceiptPending = runtimeValues
        invalidReceiptPending["IM_READ_RECEIPT_BATCH_SIZE"] = "64"
        invalidReceiptPending[
            "IM_READ_RECEIPT_BATCH_MAX_PENDING_REQUESTS"
        ] = "63"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_READ_RECEIPT_BATCH_MAX_PENDING_REQUESTS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(invalidReceiptPending)
            )
        }
    }

    @Test("prepared group-event page cache is opt-in and requires both bounds")
    func validatesPreparedGroupEventPageCachePolicy() throws {
        let defaults = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(runtimeValues)
        )
        #expect(defaults.preparedGroupEventPageCacheMaximumEntries == 0)
        #expect(defaults.preparedGroupEventPageCacheMaximumBytes == 0)
        #expect(defaults.preparedGroupEventPageCacheShardCount == 0)

        var enabled = runtimeValues
        enabled["IM_PREPARED_GROUP_EVENT_PAGE_CACHE_MAX_ENTRIES"] = "8192"
        enabled["IM_PREPARED_GROUP_EVENT_PAGE_CACHE_MAX_BYTES"] = "268435456"
        enabled["IM_PREPARED_GROUP_EVENT_PAGE_CACHE_SHARDS"] = "16"
        let configured = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(enabled)
        )
        #expect(configured.preparedGroupEventPageCacheMaximumEntries == 8_192)
        #expect(configured.preparedGroupEventPageCacheMaximumBytes == 268_435_456)
        #expect(configured.preparedGroupEventPageCacheShardCount == 16)

        var missingByteBound = runtimeValues
        missingByteBound["IM_PREPARED_GROUP_EVENT_PAGE_CACHE_MAX_ENTRIES"] = "8192"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_PREPARED_GROUP_EVENT_PAGE_CACHE_MAX_ENTRIES/IM_PREPARED_GROUP_EVENT_PAGE_CACHE_MAX_BYTES/IM_PREPARED_GROUP_EVENT_PAGE_CACHE_SHARDS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(missingByteBound)
            )
        }
    }

    @Test("runtime has no secret or capacity defaults")
    func rejectsMissingConfiguration() {
        #expect(throws: GatewayRuntimeConfigurationError.missing("IM_DATABASE_URL")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment([:]))
        }
    }

    @Test("room-log runtime limits and retention are validated")
    func validatesRoomLogRuntimeLimits() throws {
        let defaults = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(runtimeValues)
        )
        #expect(defaults.messageProjectionStateRetentionSeconds == 604_800)
        // 保留窗口默认是"永久"=不裁剪历史，与既有行为一致；窗口模式必须显式选择。
        #expect(defaults.roomLogRetentionMode == .permanent)
        #expect(defaults.roomLogRetentionWindowSeconds == GatewayRuntimeConfiguration.defaultRoomLogRetentionWindowSeconds)
        #expect(defaults.roomTurnBatchMaximumDelayMilliseconds == 2)
        #expect(defaults.directSendPolicyCacheMaximumEntries == 50_000)
        #expect(defaults.livePresenceRenewalBatchSize == 256)
        #expect(defaults.livePresenceRenewalMaximumDelayMilliseconds == 2)
        #expect(defaults.groupEventWakePollIntervalMilliseconds == 500)
        #expect(defaults.shutdownGraceMilliseconds == 20_000)

        var shared = runtimeValues
        shared["IM_MESSAGE_PROJECTION_STATE_RETENTION_SECONDS"] = "86400"
        let sharedConfiguration = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(shared)
        )
        #expect(sharedConfiguration.messageProjectionStateRetentionSeconds == 86_400)

        let roomLog = runtimeValues
        var appendBatch = roomLog
        appendBatch["IM_ROOM_TURN_BATCH_MAX_DELAY_MS"] = "2"
        let appendBatchConfiguration = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(appendBatch)
        )
        #expect(appendBatchConfiguration.directRoomLogAppendMaximumPendingRequests == 288)
        #expect(appendBatchConfiguration.roomTurnBatchMaximumDelayMilliseconds == 2)

        var burstSizedAppendBatch = appendBatch
        burstSizedAppendBatch[
            "IM_DIRECT_ROOM_LOG_APPEND_MAX_PENDING_REQUESTS"
        ] = "4096"
        #expect(try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(burstSizedAppendBatch)
        ).directRoomLogAppendMaximumPendingRequests == 4_096)

        var undersizedAppendPending = appendBatch
        undersizedAppendPending[
            "IM_DIRECT_ROOM_LOG_APPEND_MAX_PENDING_REQUESTS"
        ] = "0"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_DIRECT_ROOM_LOG_APPEND_MAX_PENDING_REQUESTS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(undersizedAppendPending)
            )
        }

        var largerPolicyCache = runtimeValues
        largerPolicyCache["IM_DIRECT_SEND_POLICY_CACHE_MAX_ENTRIES"] = "131072"
        #expect(try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(largerPolicyCache)
        ).directSendPolicyCacheMaximumEntries == 131_072)

        var invalidPolicyCache = runtimeValues
        invalidPolicyCache["IM_DIRECT_SEND_POLICY_CACHE_MAX_ENTRIES"] = "0"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_DIRECT_SEND_POLICY_CACHE_MAX_ENTRIES"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(invalidPolicyCache)
            )
        }

        var highActivityAppendBatch = appendBatch
        highActivityAppendBatch["IM_ROOM_TURN_BATCH_MAX_DELAY_MS"] = "20"
        #expect(try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(highActivityAppendBatch)
        ).roomTurnBatchMaximumDelayMilliseconds == 20)

        // The single-host deployment reserves the same 32 isolated
        // foreground permits as 12/4/16 (append/control/read). This protects
        // the read-biased 1,000 msg/s profile from being rejected on startup
        // while retaining an explicit physical-pool fence.
        var readBiasedForeground = runtimeValues
        readBiasedForeground["IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP"] = "16"
        readBiasedForeground["IM_DATABASE_FOREGROUND_CONNECTIONS_PER_EVENT_LOOP"] = "8"
        readBiasedForeground["IM_DATABASE_SYNC_CONNECTIONS_PER_EVENT_LOOP"] = "4"
        readBiasedForeground["IM_DATABASE_DELIVERY_CONNECTIONS_PER_EVENT_LOOP"] = "2"
        readBiasedForeground["IM_FOREGROUND_WRITE_DATABASE_WORK_LIMIT"] = "12"
        readBiasedForeground["IM_FOREGROUND_CONTROL_WRITE_DATABASE_WORK_LIMIT"] = "4"
        readBiasedForeground["IM_INTERACTIVE_READ_DATABASE_WORK_LIMIT"] = "16"
        readBiasedForeground["IM_SYNC_DATABASE_WORK_LIMIT"] = "16"
        let readBiasedForegroundConfiguration = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(readBiasedForeground)
        )
        #expect(readBiasedForegroundConfiguration.foregroundWriteDatabaseWorkLimit == 12)
        #expect(readBiasedForegroundConfiguration.interactiveReadDatabaseWorkLimit == 16)

        var excessiveAppendBatchDelay = appendBatch
        excessiveAppendBatchDelay["IM_ROOM_TURN_BATCH_MAX_DELAY_MS"] = "26"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_ROOM_TURN_BATCH_MAX_DELAY_MS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(excessiveAppendBatchDelay)
            )
        }

        var windowedRetention = runtimeValues
        windowedRetention["IM_ROOM_LOG_RETENTION_MODE"] = "window"
        windowedRetention["IM_ROOM_LOG_RETENTION_WINDOW_SECONDS"] = "86400"
        let windowed = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(windowedRetention)
        )
        #expect(windowed.roomLogRetentionMode == .window)
        #expect(windowed.roomLogRetentionWindowSeconds == 86_400)

        var invalidRetention = runtimeValues
        invalidRetention["IM_ROOM_LOG_RETENTION_MODE"] = "forever"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_ROOM_LOG_RETENTION_MODE")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(invalidRetention))
        }
        var invalidRetentionWindow = runtimeValues
        invalidRetentionWindow["IM_ROOM_LOG_RETENTION_WINDOW_SECONDS"] = "0"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_ROOM_LOG_RETENTION_WINDOW_SECONDS")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(invalidRetentionWindow))
        }

        var shortRetention = runtimeValues
        shortRetention["IM_MESSAGE_PROJECTION_STATE_RETENTION_SECONDS"] = "86399"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_MESSAGE_PROJECTION_STATE_RETENTION_SECONDS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(shortRetention)
            )
        }
    }

    @Test("runtime requires explicit configuration keys", arguments: [
        "IM_MAX_PROTOBUF_MESSAGE_DEPTH",
        "IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP",
        "IM_USER_SHARD_BUCKET",
    ])
    func rejectsMissingRequiredKey(key: String) {
        var values = runtimeValues
        values.removeValue(forKey: key)
        #expect(throws: GatewayRuntimeConfigurationError.missing(key)) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("server idempotency retention cannot undercut the client retry contract")
    func rejectsShortIdempotencyRetention() throws {
        var values = runtimeValues
        values["IM_IDEMPOTENCY_RETENTION_SECONDS"] = String(
            Int(IdempotencyPolicy.minimumServerRetention) - 1
        )
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_IDEMPOTENCY_RETENTION_SECONDS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(values)
            )
        }
    }

    @Test("gateway workload pools are explicit and cannot exceed the legacy ceiling")
    func validatesDatabaseWorkloadPoolBudget() {
        var missing = runtimeValues
        missing.removeValue(forKey: "IM_DATABASE_SYNC_CONNECTIONS_PER_EVENT_LOOP")
        #expect(throws: GatewayRuntimeConfigurationError.missing(
            "IM_DATABASE_SYNC_CONNECTIONS_PER_EVENT_LOOP"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(missing)
            )
        }

        var oversized = runtimeValues
        oversized["IM_DATABASE_FOREGROUND_CONNECTIONS_PER_EVENT_LOOP"] = "5"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_DATABASE_WORKLOAD_POOL_BUDGET"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(oversized)
            )
        }
    }

    @Test("route and direct authority pools stay inside the process connection ceiling")
    func userStateRoutePoolBudget() throws {
        var values = runtimeValues
        values["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = "32"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MAX_TOTAL_CONNECTIONS")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
        let controlConnections = 4
        let total = 4 * (12 + 2 + controlConnections)
        values["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = String(total - 1)
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MAX_TOTAL_CONNECTIONS")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
        values["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = String(total)
        let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(configuration.directSendControlConnectionsPerEventLoop == controlConnections)
    }

    @Test("policy control overrides preserve other pools and obey the process ceiling")
    func independentPolicyControlPool() throws {
        var values = runtimeValues
        let key = "IM_DATABASE_POLICY_CONTROL_CONNECTIONS_PER_EVENT_LOOP"
        values["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = "1000"
        let baseline = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        let count = baseline.directSendControlConnectionsPerEventLoop + 4
        values[key] = String(count)
        let configured = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(configured.directSendControlConnectionsPerEventLoop == count)
        #expect(configured.databaseWorkloadPoolBudget.messageWriteConnectionsPerEventLoop == baseline.databaseWorkloadPoolBudget.messageWriteConnectionsPerEventLoop)
        #expect(configured.databaseWorkloadPoolBudget.foregroundConnectionsPerEventLoop == baseline.databaseWorkloadPoolBudget.foregroundConnectionsPerEventLoop)
        for bad in ["0", "-1", "invalid"] {
            var invalid = values; invalid[key] = bad
            #expect(throws: GatewayRuntimeConfigurationError.invalid(key)) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(invalid))
            }
        }
        values[key] = "1000"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MAX_TOTAL_CONNECTIONS")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("message EventLoops increase without multiplying non-message or control budgets")
    func messageEventLoopsKeepNodeConnectionBudget() throws {
        var values = runtimeValues
        values["IM_DATABASE_EVENT_LOOP_THREADS"] = "2"
        values["IM_DATABASE_NON_MESSAGE_POOL_EVENT_LOOP_THREADS"] = "1"
        values["IM_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP"] = "2"
        values["IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP"] = "11"
        values["IM_DATABASE_FOREGROUND_CONNECTIONS_PER_EVENT_LOOP"] = "4"
        values["IM_DATABASE_SYNC_CONNECTIONS_PER_EVENT_LOOP"] = "1"
        values["IM_DATABASE_DELIVERY_CONNECTIONS_PER_EVENT_LOOP"] = "1"
        values["IM_DATABASE_PROJECTION_CONNECTIONS_PER_EVENT_LOOP"] = "2"
        values["IM_DATABASE_MAINTENANCE_CONNECTIONS_PER_EVENT_LOOP"] = "1"
        values["IM_FOREGROUND_WRITE_DATABASE_WORK_LIMIT"] = "5"
        values["IM_FOREGROUND_CONTROL_WRITE_DATABASE_WORK_LIMIT"] = "0"
        values["IM_INTERACTIVE_READ_DATABASE_WORK_LIMIT"] = "2"
        values["IM_SYNC_DATABASE_WORK_LIMIT"] = "1"
        values["IM_USER_PROJECTION_CONCURRENCY"] = "1"
        values["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = "23"
        let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(configuration.databasePoolEventLoopCount(for: .messageWrite) == 2)
        #expect(configuration.databasePoolEventLoopCount(for: .foreground) == 1)
        #expect(configuration.databasePoolEventLoopCount(for: .sync) == 1)
        #expect(configuration.databaseNonMessagePoolEventLoopThreads == 1)
        values["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = "22"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MAX_TOTAL_CONNECTIONS")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
        values["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = "23"
        values["IM_DATABASE_NON_MESSAGE_POOL_EVENT_LOOP_THREADS"] = "3"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_NON_MESSAGE_POOL_EVENT_LOOP_THREADS")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("PostgreSQL policy bounds every wait and the aggregate physical pool budget")
    func validatesPostgresRuntimePolicy() throws {
        let configuration = try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(runtimeValues)
        )
        #expect(configuration.databasePolicy.eventLoopThreads == 4)
        #expect(configuration.databaseWorkloadPoolBudget.totalConnectionsPerEventLoop == 8)
        #expect(configuration.databasePolicy.poolTimeoutMilliseconds == 3_000)
        #expect(configuration.databasePolicy.startupParameters.count == 1)
        #expect(configuration.databasePolicy.startupParameters.first?.0 == "options")
        #expect(
            configuration.databasePolicy.startupParameters.first?.1 ==
            "-c statement_timeout=5000 -c lock_timeout=2000 -c idle_in_transaction_session_timeout=10000"
        )

        var invalidLock = runtimeValues
        invalidLock["IM_DATABASE_LOCK_TIMEOUT_MS"] = "5001"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_DATABASE_LOCK_TIMEOUT_MS/IM_DATABASE_STATEMENT_TIMEOUT_MS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(invalidLock)
            )
        }

        var exhausted = runtimeValues
        exhausted["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = "0"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_DATABASE_MAX_TOTAL_CONNECTIONS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(exhausted)
            )
        }
    }

    @Test("the snapshot builder retains a connection alongside active projection lanes")
    func validatesProjectionLanes() throws {
        var values = runtimeValues
        values["IM_USER_PROJECTION_CONCURRENCY"] = "4"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_USER_PROJECTION_CONCURRENCY/IM_DATABASE_PROJECTION_CONNECTIONS_PER_EVENT_LOOP")) {
            try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
        values["IM_USER_PROJECTION_CONCURRENCY"] = "3"
        _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
    }

    @Test("runtime parses a complete explicit deployment configuration")
    func parsesCompleteConfiguration() throws {
        let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(runtimeValues))
        #expect(configuration.tls.port == 7443)
        #expect(configuration.databaseMaxConnectionsPerEventLoop == 8)
        #expect(configuration.frameLimits.maximumPayloadBytes == 65_536)
        #expect(configuration.maximumProtobufMessageDepth == 32)
        #expect(configuration.maximumConnections == 10_000)
        #expect(configuration.listenBacklog == 4_096)
        #expect(configuration.acceptBatchSize == 256)
        #expect(configuration.authenticatedConnectionAdmissionPolicy.maximumConnectionsPerDevice == 2)
        #expect(configuration.authenticatedConnectionAdmissionPolicy.maximumConnectionsPerUser == 8)
        #expect(configuration.commandRateLimitPolicy.deviceBurst == 64)
        #expect(configuration.maximumQueuedInboundChunks == 512)
        #expect(configuration.authenticationTimeoutMilliseconds == 10_000)
        #expect(configuration.capacityProfile.id == "standard")
        #expect(configuration.capacityProfile.limits.maxEligibleMembers == 100_000)
        #expect(configuration.workerBatchSize == 256)
        #expect(configuration.workerPollIntervalMilliseconds == 100)
        #expect(configuration.userProjectionConcurrency == 2)
        #expect(configuration.userProjectionMaximumConsecutiveBusyPasses == 16)
        #expect(configuration.userProjectionBusyDrainBudgetMilliseconds == 50)
        #expect(configuration.foregroundWriteDatabaseWorkLimit == 9)
        #expect(configuration.foregroundControlWriteDatabaseWorkLimit == 3)
        #expect(configuration.interactiveReadDatabaseWorkLimit == 4)
        #expect(configuration.syncDatabaseWorkLimit == 4)
        #expect(configuration.foregroundWriteDatabaseWorkMaximumQueued == 288)
        #expect(configuration.foregroundControlWriteDatabaseWorkMaximumQueued == 288)
        #expect(configuration.interactiveReadDatabaseWorkMaximumQueued == 96)
        #expect(configuration.syncDatabaseWorkMaximumQueued == 128)
        #expect(configuration.databaseWorkAdmissionTimeoutMilliseconds == 200)
        #expect(configuration.syncWakeCoalescingMilliseconds == 40)
        #expect(configuration.syncWakeMaximumPendingUsers == 50_000)
        #expect(configuration.syncWakeDeliveryConcurrency == 64)
        #expect(configuration.commandSuccessLogSamplePermille == 10)
        #expect(configuration.commandSlowLogThresholdMilliseconds == 250)
        #expect(configuration.commandDiagnosticLogMaximumPerSecond == 20)
        #expect(configuration.durableRetryPolicy.initialDelay == 1)
        #expect(configuration.durableRetryPolicy.maximumDelay == 60)
        #expect(configuration.durableRetryPolicy.maximumAttempts == 10)
        #expect(configuration.durableRetryPolicy.jitterFraction == 0.2)
        #expect(configuration.maintenancePollIntervalMilliseconds == 60_000)
        #expect(configuration.backlogMaintenanceIdlePollIntervalMilliseconds == 1_000)
        #expect(configuration.backlogMaintenanceMaximumConsecutiveBusyPasses == 4)
        #expect(configuration.backlogMaintenanceBusyDrainBudgetMilliseconds == 100)
        #expect(configuration.mediaWithdrawnRetentionSeconds == 2_592_000)
        #expect(configuration.idempotencyRetentionSeconds == 3_888_000)
        let expectedMetrics = try MetricsListenerConfiguration(host: "127.0.0.1", port: 9464)
        #expect(configuration.metrics == expectedMetrics)
        #expect(configuration.metricsMinimumRefreshIntervalMilliseconds == 30_000)
        #expect(configuration.metricsRefreshTimeoutMilliseconds == 4_000)
        #expect(configuration.idleTimeoutMilliseconds == 60_000)
        #expect(configuration.gatewayNodeID == "gateway-a")
        #expect(configuration.gatewayReplicaCount == 1)
        #expect(configuration.userShardRoute.bucket == "users-primary")
        #expect(configuration.userShardRoute.observedRouterEpoch == 1)
        #expect(configuration.fixedStorage.user == (try .init(bucket: "users-primary", databaseURL: "postgres://im:password@db/im")))
        #expect(configuration.fixedStorage.room.shardID == "rooms-primary")
        #expect(configuration.strangerMessagePolicy.maximumMessagesPerWindow == 3)
        #expect(configuration.strangerMessagePolicy.window == 86_400)
        #expect(configuration.contentReviewSafetyActorUserID == nil)

    }

    @Test("runtime rejects a malformed direct room owner route before readiness")
    func rejectsMalformedDirectRoomShardRoute() {
        var values = runtimeValues
        values["IM_DIRECT_ROOM_SHARD_ID"] = "rooms-load-00,,rooms-load-01"

        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DIRECT_ROOM_SHARD_ID")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("metrics exact-aggregate cadence cannot be shorter than its timeout")
    func rejectsMetricsRefreshCadenceBelowTimeout() {
        var values = runtimeValues
        values["IM_METRICS_MINIMUM_REFRESH_INTERVAL_MS"] = "3999"

        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_METRICS_REFRESH_TIMEOUT_MS/IM_METRICS_MINIMUM_REFRESH_INTERVAL_MS/IM_DATABASE_STATEMENT_TIMEOUT_MS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(values)
            )
        }
    }

    @Test("content-review safety actor must be a valid opaque user identifier")
    func validatesContentReviewSafetyActor() {
        var values = runtimeValues
        values["IM_CONTENT_REVIEW_SAFETY_ACTOR_USER_ID"] = "not-a-user-id"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_CONTENT_REVIEW_SAFETY_ACTOR_USER_ID")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("content-review mode explicitly enables or disables the durable lane")
    func parsesContentReviewMode() throws {
        var values = runtimeValues
        values["IM_CONTENT_REVIEW_MODE"] = "disabled"
        #expect(try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(values)
        ).contentReviewMode == .disabled)

        values["IM_CONTENT_REVIEW_MODE"] = "unexpected"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_CONTENT_REVIEW_MODE")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("content-review policy parses only when the trusted actor is explicitly provisioned")
    func parsesContentReviewPolicy() throws {
        var values = runtimeValues
        values["IM_CONTENT_REVIEW_SAFETY_ACTOR_USER_ID"] = "00000000-0000-0000-0000-000000000901"
        values["IM_CONTENT_REVIEW_VIOLATION_TERMS"] = "blocked, malware "
        values["IM_CONTENT_REVIEW_ESCALATION_TERMS"] = "manual-review"

        let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(configuration.contentReviewSafetyActorUserID?.rawValue == "00000000-0000-0000-0000-000000000901")
        #expect(configuration.contentReviewViolationTerms == ["blocked", "malware"])
        #expect(configuration.contentReviewEscalationTerms == ["manual-review"])
    }

    @Test("Actor routing requires its authenticated cluster configuration")
    func requiresActorConfiguration() throws {
        var values = runtimeValues
        values.removeValue(forKey: "IM_ROOM_ACTOR_CONFIGURATION_FILE")
        #expect(throws: GatewayRuntimeConfigurationError.missing("IM_ROOM_ACTOR_CONFIGURATION_FILE")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
        values["IM_ROOM_ACTOR_CONFIGURATION_FILE"] = "/run/im-room-actor/configuration.json"
        values["IM_GATEWAY_REPLICA_COUNT"] = "2"
        _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
    }

    @Test("Hybrid durable wake cadence is independently bounded")
    func validatesGroupEventWakePollInterval() throws {
        var values = runtimeValues
        values["IM_GROUP_EVENT_WAKE_POLL_INTERVAL_MS"] = "750"
        #expect(try GatewayRuntimeConfiguration(
            environment: DictionaryRuntimeEnvironment(values)
        ).groupEventWakePollIntervalMilliseconds == 750)

        values["IM_GROUP_EVENT_WAKE_POLL_INTERVAL_MS"] = "0"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_GROUP_EVENT_WAKE_POLL_INTERVAL_MS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(values)
            )
        }
        values["IM_GROUP_EVENT_WAKE_POLL_INTERVAL_MS"] = "2001"
        #expect(throws: GatewayRuntimeConfigurationError.invalid(
            "IM_GROUP_EVENT_WAKE_POLL_INTERVAL_MS"
        )) {
            _ = try GatewayRuntimeConfiguration(
                environment: DictionaryRuntimeEnvironment(values)
            )
        }
    }

    @Test("runtime bounds the durable gateway node identifier")
    func rejectsInvalidGatewayNodeID() {
        var invalidCharacter = runtimeValues
        invalidCharacter["IM_GATEWAY_NODE_ID"] = "gateway/a"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_GATEWAY_NODE_ID")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(invalidCharacter))
        }

        var overlong = runtimeValues
        overlong["IM_GATEWAY_NODE_ID"] = String(repeating: "a", count: 129)
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_GATEWAY_NODE_ID")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(overlong))
        }
    }

    @Test("the user manifest supports 1..64 unique buckets across distinct PostgreSQL URLs")
    func userStorage() throws {
        var values = runtimeValues
        let key = "IM_USER_SHARD_STORES_JSON"
        let entry = #"{"bucket":"users-primary","database_url":"postgres://im:password@db/im","schema":"im"}"#
        values[key] = "[\(entry)]"
        let config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(config.fixedStorage.user.bucket == config.userShardRoute.bucket)
        for invalid in ["[]", "null", "[\(entry),\(entry)]",
            "[\(entry.replacingOccurrences(of: "users-primary", with: "next"))]",
            "[\(entry.replacingOccurrences(of: "users-primary", with: " "))]",
            "[\(entry.replacingOccurrences(of: #""schema":"im""#, with: #""schema":"other""#))]"] {
            values[key] = invalid
            #expect(throws: GatewayRuntimeConfigurationError.invalid(key)) {
                try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }

        // Multi-bucket across distinct PostgreSQL URLs (both with explicit IM_USER_SHARD_BUCKET and omitted).
        let secondEntry = #"{"bucket":"users-secondary","database_url":"postgres://im:password@remote/im_users_1","schema":"im"}"#
        values[key] = "[\(entry),\(secondEntry)]"
        values["IM_USER_SHARD_BUCKET"] = "users-primary,users-secondary"
        let multiUser = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(multiUser.fixedStorage.users.map(\.bucket) == ["users-primary", "users-secondary"])
        #expect(multiUser.userShardRoutes.map(\.bucket) == ["users-primary", "users-secondary"])
        #expect(multiUser.fixedStorage.usersByBucket["users-secondary"]?.databaseURL == "postgres://im:password@remote/im_users_1")

        values.removeValue(forKey: "IM_USER_SHARD_BUCKET")
        let inferredBuckets = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(inferredBuckets.fixedStorage.users.map(\.bucket) == ["users-primary", "users-secondary"])
    }

    @Test("room defaults, multi-shard registry, and deterministic SHA-256 selectors validate cleanly")
    func roomStorage() throws {
        var values = runtimeValues
        let env = { (values: [String: String]) in try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values)) }
        let expected = try RoomShardStorageConfiguration(shardID: "rooms-primary", databaseURL: #require(values["IM_DATABASE_URL"]))
        #expect(try env(values).fixedStorage.room == expected)
        let valid = #"{"shard_id":"rooms-primary","database_url":"postgres://im:password@db/im"}"#
        for invalid in ["[]", "[\(valid),\(valid)]", "[\(valid.replacingOccurrences(of: "rooms-primary", with: "other"))]",
            #"[{"shard_id":"rooms-primary","database_url":"postgres://im:password@db/im","schema":"other"}]"#] {
            values["IM_ROOM_SHARD_STORES_JSON"] = invalid
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_ROOM_SHARD_STORES_JSON")) { try env(values) }
        }
        values["IM_ROOM_SHARD_STORES_JSON"] = "[\(valid)]"
        #expect(try env(values).fixedStorage.room == expected)
        values["IM_GROUP_ROOM_SHARD_ID"] = "groups-primary"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_ROOM_SHARD_STORES_JSON")) { try env(values) }

        // Multi-shard with independent direct/group lists and separate database_url entries.
        let shard0 = #"{"shard_id":"rooms-00","database_url":"postgres://im:password@db0/im","schema":"im"}"#
        let shard1 = #"{"shard_id":"rooms-01","database_url":"postgres://im:password@db1/im","schema":"im"}"#
        let groupShard = #"{"shard_id":"groups-00","database_url":"postgres://im:password@db2/im","schema":"im"}"#
        values["IM_ROOM_SHARD_STORES_JSON"] = "[\(shard0),\(shard1),\(groupShard)]"
        values["IM_DIRECT_ROOM_SHARD_ID"] = "rooms-00,rooms-01"
        values["IM_GROUP_ROOM_SHARD_ID"] = "groups-00,rooms-01"
        let multiRoom = try env(values)
        #expect(multiRoom.fixedStorage.rooms.map(\.shardID) == ["rooms-00", "rooms-01", "groups-00"])
        #expect(multiRoom.fixedStorage.directRoomShardIDs == ["rooms-00", "rooms-01"])
        #expect(multiRoom.fixedStorage.groupRoomShardIDs == ["groups-00", "rooms-01"])

        // Deterministic SHA-256 shard & bucket placement symmetry and stability.
        let userA = UserID(uuid: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!)
        let userB = UserID(uuid: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!)
        let directAB = try PostgresDirectRoomOperationStore.deterministicDirectRoomShardID(
            actorUserID: userA, targetUserID: userB, candidates: ["rooms-00", "rooms-01", "rooms-02", "rooms-03"]
        )
        let directBA = try PostgresDirectRoomOperationStore.deterministicDirectRoomShardID(
            actorUserID: userB, targetUserID: userA, candidates: ["rooms-00", "rooms-01", "rooms-02", "rooms-03"]
        )
        #expect(directAB == directBA)

        let groupOp = try GroupRoomOperationID("99999999-8888-7777-6666-555555555555")
        let groupShardA = PostgresGroupCreationOperationStore.deterministicGroupRoomShardID(
            actorUserID: userA, operationID: groupOp, candidates: ["groups-00", "groups-01", "groups-02"]
        )
        #expect(groupShardA == PostgresGroupCreationOperationStore.deterministicGroupRoomShardID(
            actorUserID: userA, operationID: groupOp, candidates: ["groups-00", "groups-01", "groups-02"]
        ))

        let bucketA = try StaticUserShardRouter.deterministicBucket(
            for: userA, buckets: ["users-00", "users-01", "users-02", "users-03"]
        )
        #expect(bucketA == (try PostgresUserShardRouter.deterministicBucket(
            for: userA, buckets: ["users-00", "users-01", "users-02", "users-03"]
        )))
    }

    @Test("APNs mode requires explicit provider and endpoint secrets")
    func rejectsIncompleteAPNSConfiguration() {
        var values = runtimeValues
        values["IM_PUSH_PROVIDER"] = "apns"
        #expect(throws: GatewayRuntimeConfigurationError.missing("IM_PUSH_ENDPOINT_ENVELOPE_KEY_BASE64")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("APNs mode parses explicit provider configuration")
    func parsesAPNSConfiguration() throws {
        var values = runtimeValues
        values["IM_PUSH_PROVIDER"] = "apns"
        values["IM_PUSH_ENDPOINT_ENVELOPE_KEY_BASE64"] = Data(repeating: 1, count: 32).base64EncodedString()
        values["IM_APNS_TEAM_ID"] = "TEAM123"
        values["IM_APNS_KEY_ID"] = "KEY123"
        values["IM_APNS_PRIVATE_KEY_RAW_BASE64"] = Data(repeating: 2, count: 32).base64EncodedString()
        values["IM_APNS_TOPIC"] = "com.example.im"
        let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        guard case .apns(let apns) = configuration.push else {
            Issue.record("Expected APNs configuration")
            return
        }
        #expect(apns.topic == "com.example.im")
    }

    @Test("metrics listener requires an explicit loopback-only address")
    func rejectsPublicMetricsAddress() {
        var publicAddress = runtimeValues
        publicAddress["IM_METRICS_HOST"] = "0.0.0.0"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_METRICS_HOST/IM_METRICS_PORT")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(publicAddress))
        }
    }

    @Test("runtime rejects an invalid durable retry budget")
    func rejectsInvalidDurableRetryBudget() {
        var values = runtimeValues
        values["IM_DURABLE_RETRY_MAX_DELAY_MS"] = "999"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DURABLE_RETRY_MAX_DELAY_MS")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }

        values = runtimeValues
        values["IM_DURABLE_RETRY_JITTER_PERCENT"] = "101"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DURABLE_RETRY_JITTER_PERCENT")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("message-write pool has its own budget without increasing the total pool ceiling")
    func validatesMessageWritePoolBudget() throws {
        var values = runtimeValues
        values["IM_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP"] = "2"
        values["IM_FOREGROUND_CONTROL_WRITE_DATABASE_WORK_LIMIT"] = "0"
        values["IM_DATABASE_FOREGROUND_CONNECTIONS_PER_EVENT_LOOP"] = "1"
        values["IM_DATABASE_PROJECTION_CONNECTIONS_PER_EVENT_LOOP"] = "2"
        let configuration = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(configuration.databaseWorkloadPoolBudget.totalConnectionsPerEventLoop == 8)
        #expect(configuration.databaseWorkloadPoolBudget.messageWriteConnectionsPerEventLoop == 2)
        #expect(configuration.databaseWorkloadPoolBudget.foregroundConnectionsPerEventLoop == 1)
        // Write admission's legacy limit is not a second send execution budget.
        #expect(configuration.foregroundWriteDatabaseWorkLimit > 8)
        values["IM_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP"] = "3"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_WORKLOAD_POOL_BUDGET")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
        values["IM_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP"] = "0"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP")) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    @Test("message pipeline and Unix transport are bounded and keep canonical shard identity")
    func messagePipelineConfiguration() throws {
        let defaults = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(runtimeValues))
        #expect(defaults.nodeRole == .all)
        for (raw, expected) in [("all", GatewayNodeRole.all), ("gateway", .gateway), ("room-core", .roomCore), ("room_core", .roomCore)] {
            var values = runtimeValues
            values["IM_NODE_ROLE"] = raw
            let config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            #expect(config.nodeRole == expected)
        }
        do {
            var values = runtimeValues
            values["IM_NODE_ROLE"] = "invalid-role"
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_NODE_ROLE")) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
        #expect(defaults.messageWritePipelineDepth == 2)
        #expect(defaults.durableSendSchedulingConfiguration().maximumCrossRoomMessages == 32)
        #expect(defaults.durableSendSchedulingConfiguration().crossRoomLingerMilliseconds == 0)
        for limit in [1, 16, 32, 64] {
            var values = runtimeValues
            values["IM_MESSAGE_WRITE_CROSS_ROOM_LIMIT"] = String(limit)
            let config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            #expect(config.durableSendSchedulingConfiguration().maximumCrossRoomMessages == limit)
        }
        for raw in ["0", "65", "invalid"] {
            var values = runtimeValues
            values["IM_MESSAGE_WRITE_CROSS_ROOM_LIMIT"] = raw
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_MESSAGE_WRITE_CROSS_ROOM_LIMIT")) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
        for linger in [0, 3, 25] {
            var values = runtimeValues
            values["IM_MESSAGE_WRITE_CROSS_ROOM_LINGER_MS"] = String(linger)
            let config = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            #expect(config.durableSendSchedulingConfiguration().crossRoomLingerMilliseconds == linger)
        }
        for raw in ["-1", "26", "invalid"] {
            var values = runtimeValues
            values["IM_MESSAGE_WRITE_CROSS_ROOM_LINGER_MS"] = raw
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_MESSAGE_WRITE_CROSS_ROOM_LINGER_MS")) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
        #expect(defaults.messageWriteUnixSockets.isEmpty)
        for depth in [1, 2] {
            var values = runtimeValues
            values["IM_DATABASE_MESSAGE_WRITE_PIPELINE_DEPTH"] = String(depth)
            #expect(try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
                .durableSendSchedulingConfiguration().pipelineDepth == depth)
        }
        for raw in ["0", "3", "invalid"] {
            var values = runtimeValues; values["IM_DATABASE_MESSAGE_WRITE_PIPELINE_DEPTH"] = raw
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MESSAGE_WRITE_PIPELINE_DEPTH")) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
        var values = runtimeValues
        let url = values["IM_DATABASE_URL"]!
        let mapping = [url: "/tmp/.s.PGSQL.5432"]
        values["IM_DATABASE_MESSAGE_WRITE_UNIX_SOCKETS_JSON"] = String(decoding: try JSONEncoder().encode(mapping), as: UTF8.self)
        let sockets = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(sockets.databaseURL == defaults.databaseURL)
        #expect(sockets.messageWriteUnixSockets == mapping)
        for mapping in [[url: "relative"], [url: "/" + String(repeating: "a", count: 103)],
            [url: "/tmp/\u{0}bad"], ["postgres://unknown/db": "/tmp/socket"], [:]] {
            values["IM_DATABASE_MESSAGE_WRITE_UNIX_SOCKETS_JSON"] = String(decoding: try JSONEncoder().encode(mapping), as: UTF8.self)
            #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MESSAGE_WRITE_UNIX_SOCKETS_JSON")) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
            }
        }
    }

    @Test
    func localDatabasePoolSocketRequiresAnExplicitLocalNonTLSEndpoint() throws {
        let key = "IM_DATABASE_POOL_UNIX_SOCKET"
        let url = "postgresql://bench@127.0.0.1:55432/rooms?sslmode=disable"
        let socket = "/private/tmp/db/.s.PGSQL.55432"
        var values = runtimeValues
        values["IM_DATABASE_URL"] = url
        #expect(try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values)).databasePoolUnixSocket == nil)
        values[key] = socket
        let local = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        #expect(local.databasePoolUnixSocket == socket)
        #expect(local.roomCDCDatabaseURL == url)
        for (endpoint, path) in [(url, "relative"), (url, "/tmp/\u{0}bad"), (url, "/" + String(repeating: "a", count: 103)),
            (url.replacingOccurrences(of: "127.0.0.1", with: "db"), socket),
            (url.replacingOccurrences(of: "disable", with: "require"), socket), (url + "&tlsmode=require", socket)] {
            var invalid = values
            invalid["IM_DATABASE_URL"] = endpoint
            invalid[key] = path
            #expect(throws: GatewayRuntimeConfigurationError.invalid(key)) {
                _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(invalid))
            }
        }
        values["IM_DATABASE_MESSAGE_WRITE_UNIX_SOCKETS_JSON"] = String(decoding: try JSONEncoder().encode([url: socket]), as: UTF8.self)
        #expect(throws: GatewayRuntimeConfigurationError.invalid(key)) {
            _ = try GatewayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        }
    }

    private var runtimeValues: [String: String] {
        [
            "IM_DATABASE_URL": "postgres://im:password@db/im",
            "IM_DATABASE_EVENT_LOOP_THREADS": "4",
            "IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP": "8",
            "IM_DATABASE_FOREGROUND_CONNECTIONS_PER_EVENT_LOOP": "4",
            "IM_DATABASE_SYNC_CONNECTIONS_PER_EVENT_LOOP": "1",
            "IM_DATABASE_DELIVERY_CONNECTIONS_PER_EVENT_LOOP": "1",
            "IM_DATABASE_PROJECTION_CONNECTIONS_PER_EVENT_LOOP": "1",
            "IM_DATABASE_MAINTENANCE_CONNECTIONS_PER_EVENT_LOOP": "1",
            "IM_DATABASE_MAX_TOTAL_CONNECTIONS": "512",
            "IM_DATABASE_CONNECT_TIMEOUT_MS": "5000",
            "IM_DATABASE_POOL_TIMEOUT_MS": "3000",
            "IM_DATABASE_STATEMENT_TIMEOUT_MS": "5000",
            "IM_DATABASE_LOCK_TIMEOUT_MS": "2000",
            "IM_DATABASE_IDLE_TRANSACTION_TIMEOUT_MS": "10000",
            "IM_TLS_HOST": "0.0.0.0",
            "IM_TLS_PORT": "7443",
            "IM_TLS_CERTIFICATE_CHAIN_PATH": "/run/secrets/tls-chain.pem",
            "IM_TLS_PRIVATE_KEY_PATH": "/run/secrets/tls-key.pem",
            "IM_ACCESS_TOKEN_HMAC_KEY_BASE64": Data(repeating: 3, count: 32).base64EncodedString(),
            "IM_GROUP_INVITE_TOKEN_HMAC_KEY_BASE64": Data(repeating: 8, count: 32).base64EncodedString(),
            "IM_CAPABILITY_PROFILE": "base",
            "IM_MAX_FRAME_BYTES": "65536",
            "IM_MAX_PROTOBUF_MESSAGE_DEPTH": "32",
            "IM_MAX_IN_FLIGHT_REQUESTS": "32",
            "IM_MAX_CONNECTIONS": "10000",
            "IM_LISTEN_BACKLOG": "4096",
            "IM_ACCEPT_BATCH_SIZE": "256",
            "IM_MAX_CONNECTIONS_PER_DEVICE": "2",
            "IM_MAX_CONNECTIONS_PER_USER": "8",
            "IM_DEVICE_COMMANDS_PER_SECOND": "32",
            "IM_DEVICE_COMMAND_BURST": "64",
            "IM_USER_COMMANDS_PER_SECOND": "128",
            "IM_USER_COMMAND_BURST": "256",
            "IM_RATE_LIMIT_MAX_TRACKED_IDENTITIES": "20000",
            "IM_MAX_QUEUED_INBOUND_BYTES": "262144",
            "IM_MAX_QUEUED_INBOUND_CHUNKS": "512",
            "IM_AUTHENTICATION_TIMEOUT_MS": "10000",
            "IM_IDLE_TIMEOUT_MS": "60000",
            "IM_WORKER_BATCH_SIZE": "256",
            "IM_WORKER_POLL_INTERVAL_MS": "100",
            "IM_USER_PROJECTION_CONCURRENCY": "2",
            "IM_USER_PROJECTION_MAX_CONSECUTIVE_BUSY_PASSES": "16",
            "IM_USER_PROJECTION_BUSY_DRAIN_BUDGET_MS": "50",
            "IM_FOREGROUND_WRITE_DATABASE_WORK_LIMIT": "9",
            "IM_FOREGROUND_CONTROL_WRITE_DATABASE_WORK_LIMIT": "3",
            "IM_INTERACTIVE_READ_DATABASE_WORK_LIMIT": "4",
            "IM_SYNC_DATABASE_WORK_LIMIT": "4",
            "IM_FOREGROUND_WRITE_DATABASE_WORK_MAX_QUEUED": "288",
            "IM_FOREGROUND_CONTROL_WRITE_DATABASE_WORK_MAX_QUEUED": "288",
            "IM_INTERACTIVE_READ_DATABASE_WORK_MAX_QUEUED": "96",
            "IM_SYNC_DATABASE_WORK_MAX_QUEUED": "128",
            "IM_DATABASE_WORK_ADMISSION_TIMEOUT_MS": "200",
            "IM_SYNC_WAKE_COALESCING_MS": "40",
            "IM_SYNC_WAKE_MAX_PENDING_USERS": "50000",
            "IM_SYNC_WAKE_DELIVERY_CONCURRENCY": "64",
            "IM_COMMAND_SUCCESS_LOG_SAMPLE_PERMILLE": "10",
            "IM_COMMAND_SLOW_LOG_THRESHOLD_MS": "250",
            "IM_COMMAND_DIAGNOSTIC_LOG_MAX_PER_SECOND": "20",
            "IM_DURABLE_RETRY_INITIAL_DELAY_MS": "1000",
            "IM_DURABLE_RETRY_MAX_DELAY_MS": "60000",
            "IM_DURABLE_RETRY_MAX_ATTEMPTS": "10",
            "IM_DURABLE_RETRY_JITTER_PERCENT": "20",
            "IM_MAINTENANCE_POLL_INTERVAL_MS": "60000",
            "IM_BACKLOG_MAINTENANCE_IDLE_POLL_INTERVAL_MS": "1000",
            "IM_BACKLOG_MAINTENANCE_MAX_CONSECUTIVE_BUSY_PASSES": "4",
            "IM_BACKLOG_MAINTENANCE_BUSY_DRAIN_BUDGET_MS": "100",
            "IM_MEDIA_WITHDRAWN_RETENTION_SECONDS": "2592000",
            "IM_IDEMPOTENCY_RETENTION_SECONDS": "3888000",
            "IM_METRICS_HOST": "127.0.0.1",
            "IM_METRICS_PORT": "9464",
            "IM_METRICS_MINIMUM_REFRESH_INTERVAL_MS": "30000",
            "IM_METRICS_REFRESH_TIMEOUT_MS": "4000",
            "IM_GATEWAY_NODE_ID": "gateway-a",
            "IM_GATEWAY_REPLICA_COUNT": "1",
            "IM_ROOM_ACTOR_CONFIGURATION_FILE": "/run/im-room-actor/configuration.json",
            "IM_USER_SHARD_BUCKET": "users-primary",
            "IM_DIRECT_ROOM_SHARD_ID": "rooms-primary",
            "IM_GROUP_ROOM_SHARD_ID": "rooms-primary",
            "IM_STRANGER_MESSAGE_MAX_PER_WINDOW": "3",
            "IM_STRANGER_MESSAGE_WINDOW_SECONDS": "86400",
            "IM_CONTENT_REVIEW_MODE": "enabled",
            "IM_CAPACITY_PROFILE_ID": "standard",
            "IM_MAX_ELIGIBLE_MEMBERS": "100000",
            "IM_MAX_COMMANDS_PER_WINDOW": "1000",
            "IM_RATE_LIMIT_RETRY_AFTER_SECONDS": "3",
        ]
    }
}
