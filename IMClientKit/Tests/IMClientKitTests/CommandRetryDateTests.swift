import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

struct CommandRetryDateTests {
    @Test(arguments: [Double.nan, .infinity, -.infinity, 0, -1, .leastNonzeroMagnitude])
    func invalidDelay(delay: Double) {
        #expect(throws: CommandRetrySchedulerError.invalidDate) {
            try commandRetryDate(now: Date(timeIntervalSince1970: 1_000), delay: delay)
        }
    }

    @Test(arguments: [-1.0, 0, 1_000])
    func preservesFiniteClock(seconds: Double) throws {
        #expect(try commandRetryDate(now: Date(timeIntervalSince1970: seconds), delay: 1) == Date(timeIntervalSince1970: seconds + 1))
    }
}
