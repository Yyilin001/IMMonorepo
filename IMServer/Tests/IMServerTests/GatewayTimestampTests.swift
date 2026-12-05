@testable import IMServerGateway
@testable import IMServerContracts
import Foundation
import Testing

struct GatewayTimestampTests {
    @Test("Wire timestamp boundaries preserve signed milliseconds and reject overflow")
    func signedMilliseconds() throws {
        for seconds in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, Double(Int64.max) / 1_000] {
            #expect(throws: GatewayTimestampError.self) { try gatewayMilliseconds(Date(timeIntervalSince1970: seconds)) }
        }
        #expect(try gatewayMilliseconds(Date(timeIntervalSince1970: 1.25)) == 1_250)
        #expect(try gatewayMilliseconds(Date(timeIntervalSince1970: -1.25)) == -1_250)
        #expect(try gatewayMilliseconds(Date(timeIntervalSince1970: 0)) == 0)
        let nearUpperBound = Double(Int64.max) / 1_000 - 16
        #expect(try gatewayMilliseconds(Date(timeIntervalSince1970: nearUpperBound)) == Int64(exactly: (nearUpperBound * 1_000).rounded(.towardZero)))
    }

    @Test("Elapsed metrics floor monotonic durations and reject negative or overflowing intervals")
    func elapsedMillisecondsBounds() {
        for duration: Duration in [.zero, .nanoseconds(-1), .seconds(-1), .seconds(Int64.min), .seconds(Int64.max)] {
            #expect(elapsedMilliseconds(duration) == 0)
        }
        #expect(elapsedMilliseconds(.microseconds(999)) == 0)
        #expect(elapsedMilliseconds(.microseconds(1_001)) == 1)
        #expect(elapsedMilliseconds(.seconds(1) + .milliseconds(250)) == 1_250)
        let maximum = Duration.seconds(Int64(UInt64.max / 1_000)) + .milliseconds(Int64(UInt64.max % 1_000))
        #expect(elapsedMilliseconds(maximum) == UInt64.max)
        #expect(elapsedMilliseconds(maximum + .milliseconds(1)) == 0)
        let start = ContinuousClock.now
        #expect(elapsedMilliseconds(since: start, now: start.advanced(by: .milliseconds(25))) == 25)
    }


}
