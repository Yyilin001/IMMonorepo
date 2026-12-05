import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import Testing
@testable import IMApp

@MainActor
@Suite("Projection refresh ownership", .timeLimit(.minutes(1)))
struct ProjectionRefreshObserverTests {
    @Test("projection notifier and refresh owner preserve the real commit stamp")
    func committedStampReachesSnapshotBoundary() async {
        let diagnostics = NetworkDiagnostics()
        let notifier = ProjectionChangeNotifier()
        let owner = ProjectionRefreshObserver {
            ProjectionVisibilityScope.conversationCommit?.didPublishSnapshot()
        }
        let subscription = await notifier.updates(scopes: .conversations)
        let task = Task { await owner.run(subscription) }
        let stamp = ConversationCommitMeasurement(committedAt: .now, diagnostics: diagnostics)
        await notifier.publish(.init(scopes: .conversations, requiresImmediateRefresh: true, conversationCommit: stamp))
        for _ in 0..<10_000 { if !diagnostics.snapshot().projections.isEmpty { break }; await Task.yield() }
        #expect(diagnostics.snapshot().projections.first?.phase == .didCommitToConversationSnapshot)
        await notifier.finish(); await task.value
    }

    @Test("ordinary updates merge into one follow-up without cancelling the active read")
    func ordinaryUpdatesAreBounded() async throws {
        let probe = ProjectionRefreshProbe()
        let notifier = ProjectionChangeNotifier()
        let owner = ProjectionRefreshObserver { await probe.refresh() }
        let updates = await notifier.updates()
        let observation = Task { await owner.run(updates) }
        await probe.waitForStarts(1)
        for generation in 1...40 { owner.submit(.init(generation: UInt64(generation), requiresImmediateRefresh: false)) }
        await probe.release(1)
        await probe.waitForStarts(2)
        #expect(await probe.committed == [1])
        #expect(await probe.cancelled.isEmpty)
        await probe.release(2)
        await probe.waitForFinishes(2)
        await notifier.finish()
        await observation.value
        #expect(await probe.started == 2)
        #expect(await probe.maximumActive == 1)
        #expect(await probe.committed == [1, 2])
    }

    @Test("urgent work cancels and drains the old read; page exit drains its replacement")
    func urgentReadAndExit() async throws {
        let probe = ProjectionRefreshProbe()
        let notifier = ProjectionChangeNotifier()
        let owner = ProjectionRefreshObserver { await probe.refresh() }
        let observation = Task { await owner.run(await notifier.updates()) }
        await probe.waitForStarts(1)
        owner.submit(.init(generation: 1, requiresImmediateRefresh: true))
        await probe.waitForStarts(2)
        #expect(await probe.finished == [1])
        #expect(await probe.cancelled == [1])
        #expect(await probe.committed.isEmpty)
        #expect(await probe.maximumActive == 1)
        observation.cancel()
        await observation.value
        #expect(await probe.finished == [1, 2])
        #expect(await probe.cancelled == [1, 2])
        #expect(await probe.activeCount == 0)
        await notifier.finish()
    }

    @Test("urgent replacement keeps scopes from the canceled request")
    func urgentReplacementPreservesScopes() async throws {
        let probe = ProjectionRefreshProbe()
        let owner = ProjectionRefreshObserver { request in await probe.refresh(request) }
        let notifier = ProjectionChangeNotifier()
        let observation = Task { await owner.run(await notifier.updates()) }
        await probe.waitForStarts(1)
        await probe.release(1)
        await probe.waitForFinishes(1)
        owner.submit(.init(generation: 1, requiresImmediateRefresh: false, scopes: .conversationTimeline, roomIDs: ["room-a"]))
        await probe.waitForStarts(2)
        owner.submit(.init(generation: 2, requiresImmediateRefresh: true, scopes: .conversationMetadata, roomIDs: ["room-a"]))
        await probe.waitForStarts(3)
        #expect(await probe.requests.last?.scopes == [.conversationTimeline, .conversationMetadata])
        #expect(await probe.requests.last?.roomIDs == ["room-a"])
        observation.cancel()
        await observation.value
        await notifier.finish()
    }
}

private actor ProjectionRefreshProbe {
    private(set) var started = 0
    private(set) var finished: [Int] = []
    private(set) var cancelled: [Int] = []
    private(set) var committed: [Int] = []
    private(set) var maximumActive = 0
    private(set) var requests: [ProjectionChangeNotifier.Request] = []
    private var active = Set<Int>()
    private var gates: [Int: CheckedContinuation<Void, Never>] = [:]
    private var arrivals: [(Bool, Int, CheckedContinuation<Void, Never>)] = []
    var activeCount: Int { active.count }

    func refresh() async {
        started += 1
        let id = started
        active.insert(id)
        maximumActive = max(maximumActive, active.count)
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                gates[id] = continuation
                notifyArrivals()
                if Task.isCancelled { cancel(id) }
            }
        }, onCancel: { Task { await self.cancel(id) } })
        if !Task.isCancelled { committed.append(id) }
        active.remove(id)
        finished.append(id)
        notifyArrivals()
    }
    func refresh(_ request: ProjectionChangeNotifier.Request) async {
        requests.append(request)
        await refresh()
    }
    func release(_ id: Int) { gates.removeValue(forKey: id)?.resume() }
    private func cancel(_ id: Int) {
        guard let continuation = gates.removeValue(forKey: id) else { return }
        cancelled.append(id)
        continuation.resume()
    }
    func waitForStarts(_ count: Int) async {
        guard started < count || (gates[count] == nil && !finished.contains(count)) else { return }
        await withCheckedContinuation { arrivals.append((true, count, $0)) }
    }
    func waitForFinishes(_ count: Int) async {
        guard finished.count < count else { return }
        await withCheckedContinuation { arrivals.append((false, count, $0)) }
    }
    private func notifyArrivals() {
        let ready = arrivals.filter { ($0.0 ? started : finished.count) >= $0.1 }
        arrivals.removeAll { ($0.0 ? started : finished.count) >= $0.1 }
        for (_, _, continuation) in ready { continuation.resume() }
    }
}
