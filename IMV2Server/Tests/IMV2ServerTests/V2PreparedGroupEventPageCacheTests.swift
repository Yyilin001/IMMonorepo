@testable import IMV2ServerContracts
import Foundation
import IMV2Core
import Testing
@testable import IMV2ServerGateway

struct V2PreparedGroupEventPageCacheTests {
    @Test("a cold group page has one shard-local producer under concurrent fan-out")
    func singleFlightsColdPage() async throws {
        let cache = V2PreparedGroupEventPageCache(configuration: .init(
            maximumEntries: 64,
            maximumBytes: 8_388_608,
            shardCount: 16
        ))
        try await withThrowingTaskGroup(of: V2Frame?.self) { group in
            for requestID in 1 ... 128 {
                group.addTask {
                    try cache.frame(
                        for: pageEnvelope(requestID: UInt64(requestID), lastSequence: 16),
                        frameVersion: UInt8(IMV2ProtocolVersion.current),
                        compression: nil,
                        maximumUncompressedPayloadBytes: 65_536,
                        compressionThresholdBytes: 1_024,
                        maximumExpansionRatio: 64
                    )
                }
            }
            for try await frame in group {
                #expect(frame?.flags == [.headerBoundRequestID])
            }
        }
        let snapshot = cache.snapshot()
        #expect(snapshot.misses == 1)
        #expect(snapshot.hits == 127)
        #expect(snapshot.entries == 1)
    }

    @Test("prepared group pages share payload bytes while request correlation stays in the frame header")
    func sharesPayloadAcrossRequestIDs() throws {
        let cache = V2PreparedGroupEventPageCache(configuration: .init(
            maximumEntries: 8,
            maximumBytes: 1_048_576,
            shardCount: 4
        ))
        let first = try #require(try cache.frame(
            for: pageEnvelope(requestID: 101, lastSequence: 2),
            frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: nil,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1_024,
            maximumExpansionRatio: 64
        ))
        let second = try #require(try cache.frame(
            for: pageEnvelope(requestID: 202, lastSequence: 2),
            frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: nil,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1_024,
            maximumExpansionRatio: 64
        ))

        #expect(first.payload == second.payload)
        #expect(first.requestID == 101)
        #expect(second.requestID == 202)
        #expect(first.flags == [.headerBoundRequestID])
        #expect(try V2ServerProtobufFrameCodec.decode(first).requestID == 101)
        #expect(try V2ServerProtobufFrameCodec.decode(second).requestID == 202)
        #expect(cache.snapshot() == .init(entries: 1, bytes: 2 * first.payload.count, hits: 1, misses: 1, evictions: 0))
    }

    @Test("prepared cache keys immutable event-page identity and keeps compression representations separate")
    func separatesPagesAndRepresentations() throws {
        let cache = V2PreparedGroupEventPageCache(configuration: .init(
            maximumEntries: 8,
            maximumBytes: 1_048_576,
            shardCount: 4
        ))
        let plain = try #require(try cache.frame(
            for: pageEnvelope(requestID: 1, lastSequence: 2),
            frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: nil,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1,
            maximumExpansionRatio: 1_024
        ))
        let compressed = try #require(try cache.frame(
            for: pageEnvelope(requestID: 2, lastSequence: 2),
            frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: .zlib,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1,
            maximumExpansionRatio: 1_024
        ))
        let differentPage = try #require(try cache.frame(
            for: pageEnvelope(requestID: 3, lastSequence: 3),
            frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: nil,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1,
            maximumExpansionRatio: 1_024
        ))

        #expect(plain.flags == [.headerBoundRequestID])
        #expect(compressed.flags == [.compressed, .headerBoundRequestID])
        #expect(compressed.payload != plain.payload)
        #expect(differentPage.payload != plain.payload)
        #expect(try V2ServerProtobufFrameCodec.decode(
            compressed,
            compression: .zlib,
            maximumExpansionRatio: 1_024
        ).requestID == 2)
        let snapshot = cache.snapshot()
        #expect(snapshot.entries == 3)
        #expect(snapshot.misses == 3)
    }

    @Test("prepared cache is bounded and ignores ordinary responses and older protocols")
    func enforcesBoundsAndScope() throws {
        let cache = V2PreparedGroupEventPageCache(configuration: .init(
            maximumEntries: 1,
            maximumBytes: 65_536,
            shardCount: 1
        ))
        _ = try cache.frame(
            for: pageEnvelope(requestID: 1, lastSequence: 2),
            frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: nil,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1_024,
            maximumExpansionRatio: 64
        )
        _ = try cache.frame(
            for: pageEnvelope(requestID: 2, lastSequence: 3),
            frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: nil,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1_024,
            maximumExpansionRatio: 64
        )
        var acknowledged = IMV2Envelope()
        acknowledged.requestID = 4
        acknowledged.protocolVersion = IMV2ProtocolVersion.current
        acknowledged.acknowledged = .init()

        #expect(cache.snapshot().entries == 1)
        #expect(cache.snapshot().evictions == 1)
        #expect(try cache.frame(
            for: acknowledged,
            frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: nil,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1_024,
            maximumExpansionRatio: 64
        ) == nil)
        #expect(try cache.frame(
            for: pageEnvelope(requestID: 5, lastSequence: 2),
            frameVersion: 20,
            compression: nil,
            maximumUncompressedPayloadBytes: 65_536,
            compressionThresholdBytes: 1_024,
            maximumExpansionRatio: 64
        ) == nil)
    }

    @Test("the decoded page always matches the authorized page, including interior event contents")
    func preservesEveryAuthorizedEvent() throws {
        let cache = V2PreparedGroupEventPageCache(configuration: .init(maximumEntries: 4, maximumBytes: 65_536, shardCount: 1))
        let first = pageEnvelope(requestID: 1, lastSequence: 3)
        var edited = first
        edited.requestID = 2
        edited.groupEventPage.events[1].payload = Data("updated projection".utf8)
        var filtered = first
        filtered.requestID = 3
        filtered.groupEventPage.events[1].sourceEventID = "alternate visible event"
        for page in [first, edited, filtered, first] {
            let encoded = try #require(try cache.frame(for: page, frameVersion: UInt8(IMV2ProtocolVersion.current),
                compression: nil, maximumUncompressedPayloadBytes: 65_536, compressionThresholdBytes: 1_024, maximumExpansionRatio: 64))
            #expect(try V2ServerProtobufFrameCodec.decode(encoded) == page)
        }
        #expect(cache.snapshot().hits == 1)
    }

    @Test("each connection's size, compression threshold and expansion limits hold on a warm page")
    func honorsEncodingLimits() throws {
        let cache = V2PreparedGroupEventPageCache(configuration: .init(maximumEntries: 8, maximumBytes: 131_072, shardCount: 1))
        let page = pageEnvelope(requestID: 1, lastSequence: 8)
        func frame(limit: Int = 65_536, threshold: Int = 1, ratio: Int = 1_024) throws -> V2Frame {
            try #require(try cache.frame(for: page, frameVersion: UInt8(IMV2ProtocolVersion.current),
                compression: .zlib, maximumUncompressedPayloadBytes: limit, compressionThresholdBytes: threshold, maximumExpansionRatio: ratio))
        }
        #expect(try frame().flags.contains(.compressed))
        #expect(throws: V2ServerProtobufFrameCodecError.uncompressedPayloadTooLarge) { try frame(limit: 100) }
        #expect(try !frame(threshold: 65_536).flags.contains(.compressed))
        #expect(try !frame(ratio: 1).flags.contains(.compressed))
    }

    @Test("compressed entries must fit both the original page and the encoded payload")
    func boundsRetainedPageContents() throws {
        let cache = V2PreparedGroupEventPageCache(configuration: .init(maximumEntries: 4, maximumBytes: 512, shardCount: 1))
        let page = pageEnvelope(requestID: 7, lastSequence: 8)
        let frame = try #require(try cache.frame(for: page, frameVersion: UInt8(IMV2ProtocolVersion.current),
            compression: .zlib, maximumUncompressedPayloadBytes: 65_536, compressionThresholdBytes: 1, maximumExpansionRatio: 1_024))
        #expect(frame.flags.contains(.compressed))
        #expect(frame.payload.count < 512)
        #expect(cache.snapshot().entries == 0)
    }

    private func pageEnvelope(requestID: UInt64, lastSequence: UInt64) -> IMV2Envelope {
        var envelope = IMV2Envelope()
        envelope.requestID = requestID
        envelope.protocolVersion = IMV2ProtocolVersion.current
        envelope.groupEventPage = .init()
        envelope.groupEventPage.roomID = "group-prepared-cache-test"
        envelope.groupEventPage.nextRoomSequence = lastSequence + 1
        envelope.groupEventPage.hasMore_p = true
        envelope.groupEventPage.events = (1 ... lastSequence).map { sequence in
            var event = IMV2GroupEvent()
            event.sourceEventID = "event-\(sequence)"
            event.roomSequence = sequence
            event.projectionKind = "message"
            event.payload = Data(repeating: UInt8(sequence), count: 512)
            return event
        }
        return envelope
    }
}
