import Foundation

extension V2AdaptiveWorkerCadence {
    /// Poll once immediately. Storage failures count as idle passes. Cancellation ends the loop.
    package func run(pass: (Self) async throws -> Bool, onFailure: (any Error) -> Void,
                     sleep: (Duration) async throws -> Void = v2Sleep(for:)) async {
        var cadence = self
        while !Task.isCancelled {
            let didWork: Bool
            do { didWork = try await pass(cadence) }
            catch is CancellationError { return }
            catch { onFailure(error); didWork = false }
            do { try await sleep(cadence.delayAfterPass(didWork: didWork)) }
            catch { return }
        }
    }
}

extension V2BoundedBusyDrainCadence {
    /// Bound consecutive busy passes while allowing an active queue to drain without an idle delay.
    package func run(pass: () async throws -> Bool, onFailure: (any Error) -> Void,
                     sleep: (Duration) async throws -> Void = v2Sleep(for:)) async {
        var cadence = self
        while !Task.isCancelled {
            let start = ContinuousClock.now
            let didWork: Bool
            do { didWork = try await pass() }
            catch is CancellationError { return }
            catch { onFailure(error); didWork = false }
            switch cadence.decisionAfterPass(didWork: didWork, passDuration: start.duration(to: .now)) {
            case .continueImmediately: continue
            case .yield: await Task.yield()
            case .sleep(let duration):
                do { try await sleep(duration) }
                catch { return }
            }
        }
    }
}
