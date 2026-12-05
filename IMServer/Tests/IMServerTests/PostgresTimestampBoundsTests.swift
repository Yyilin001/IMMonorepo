@testable import IMServerContracts
import Foundation
import Testing

@Suite("PostgreSQL timestamp bounds")
struct PersistenceTimestampBoundsTests {
    @Test("Raw PostgreSQL timestamp offsets retain exact one-microsecond boundaries")
    func exactMicrosecondBounds() {
        for value: Int64 in [0, -211_813_488_000_000_000, 9_223_371_331_199_999_999] {
            #expect(postgresTimestampMicrosecondsCanEncode(value))
        }
        for value: Int64 in [.min, .max, -211_813_488_000_000_001, 9_223_371_331_200_000_000] {
            #expect(!postgresTimestampMicrosecondsCanEncode(value))
        }
    }

    @Test("Absolute grant deadlines remain ordered in database microseconds")
    func absoluteTimestampBounds() {
        let now = Date(timeIntervalSince1970: 946_684_800.00000025)
        let sameMicrosecond = Date(timeIntervalSince1970: 946_684_800.00000075)
        #expect(now < sameMicrosecond)
        #expect(!postgresTimestampPrecedes(now, sameMicrosecond))
        #expect(!postgresTimestampPrecedes(now, now))
        #expect(!postgresTimestampPrecedes(now, now.addingTimeInterval(-1)))
        #expect(postgresTimestampPrecedes(now, now.addingTimeInterval(1)))
        for seconds in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 1e14, -1e14, -1e12] {
            let invalid = Date(timeIntervalSince1970: seconds)
            #expect(!postgresTimestampPrecedes(now, invalid))
            #expect(!postgresTimestampPrecedes(invalid, now))
        }
    }

    @Test("Retention cutoff validates the lower database bound and preserves a positive age")
    func pastTimestampBounds() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        for interval in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 0, -1, .leastNonzeroMagnitude] {
            #expect(postgresPastTimestamp(now: now, interval: interval) == nil)
        }
        for seconds in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 1e14, -1e14, -1e12] {
            #expect(postgresPastTimestamp(now: .init(timeIntervalSince1970: seconds), interval: 60) == nil)
        }
        let lower = Date(timeIntervalSince1970: 946_684_800 - 211_813_488_000 + 30)
        #expect(postgresTimestampCanEncode(lower))
        #expect(postgresPastTimestamp(now: lower, interval: 60) == nil)
        for date in [now, Date(timeIntervalSince1970: -100_000_000_000)] {
            #expect(postgresPastTimestamp(now: date, interval: 60) == date.addingTimeInterval(-60))
        }
    }

    @Test("Expiry validates the actual database range and survives timestamp precision loss")
    func futureTimestampBounds() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        for interval in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 0, -1, .leastNonzeroMagnitude, 0.0000001] {
            #expect(postgresFutureTimestamp(now: now, interval: interval) == nil)
        }
        for seconds in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 1e14, -1e14, -1e12] {
            #expect(postgresFutureTimestamp(now: .init(timeIntervalSince1970: seconds), interval: 60) == nil)
        }
        let upper = Date(timeIntervalSince1970: 946_684_800 + 9_223_371_331_200 - 30)
        #expect(postgresTimestampCanEncode(upper))
        #expect(postgresFutureTimestamp(now: upper, interval: 60) == nil)
        for date in [now, Date(timeIntervalSince1970: -100_000_000_000), Date(timeIntervalSince1970: 946_684_800 - 211_813_488_000)] {
            #expect(postgresFutureTimestamp(now: date, interval: 60) == date.addingTimeInterval(60))
        }
    }
}
