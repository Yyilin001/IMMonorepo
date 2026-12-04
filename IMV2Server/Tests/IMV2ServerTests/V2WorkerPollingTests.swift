import IMV2ServerApplication
import Testing

struct V2WorkerPollingTests {
    enum Failure: Error { case store }

    @Test func adaptivePassesPreserveBatchLimitsAndRetryDelay() async {
        var limits = [Int](), delays = [Duration](), failures = 0
        await V2AdaptiveWorkerCadence(minimumIntervalMilliseconds: 5).run { cadence in
            limits.append(cadence.claimLimit(configuredLimit: 32))
            switch limits.count {
            case 1: throw Failure.store
            case 2: return false
            case 3: return true
            default: throw CancellationError()
            }
        } onFailure: { _ in failures += 1 } sleep: { delays.append($0) }
        #expect(limits == [32, 1, 1, 32])
        #expect(delays == [.milliseconds(5), .milliseconds(10), .milliseconds(5)])
        #expect(failures == 1)
    }

    @Test func configuredMinimumAboveTwoSecondsIsHonored() {
        var adaptive = V2AdaptiveWorkerCadence(minimumIntervalMilliseconds: 3_000)
        var drain = V2BoundedBusyDrainCadence(minimumIdleIntervalMilliseconds: 3_000,
            maximumConsecutiveBusyPasses: 2, maximumConsecutiveBusyDurationMilliseconds: 100)
        for _ in 0..<3 {
            #expect(adaptive.delayAfterPass(didWork: false) == .seconds(3))
            #expect(drain.decisionAfterPass(didWork: false, passDuration: .zero) == .sleep(.seconds(3)))
        }
    }

    @Test func busyWorkDrainsAndIdleFailureBacksOff() async {
        var passes = 0, failures = 0, delays = [Duration]()
        let cadence = V2BoundedBusyDrainCadence(minimumIdleIntervalMilliseconds: 5,
            maximumConsecutiveBusyPasses: 2, maximumConsecutiveBusyDurationMilliseconds: 100)
        await cadence.run {
            passes += 1
            switch passes {
            case 1, 2: return true
            case 3: throw Failure.store
            default: return false
            }
        } onFailure: { _ in failures += 1 } sleep: {
            delays.append($0)
            if delays.count == 2 { throw CancellationError() }
        }
        #expect(passes == 4)
        #expect(failures == 1)
        #expect(delays == [.milliseconds(5), .milliseconds(10)])
    }
}
