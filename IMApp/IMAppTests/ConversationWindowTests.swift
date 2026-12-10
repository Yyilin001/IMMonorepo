import ConversationListKit
import Foundation
import SwiftUI
import UIKit
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMApp
import Testing

@MainActor
@Suite("Conversation window production integration", .serialized, .timeLimit(.minutes(1)))
struct ConversationWindowTests {
    @Test("完整会话目录始终采用最新排序并移除已隐藏会话")
    func productionWindowLifecycle() async throws {
        let local = try GRDBLocalSyncStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "im-app-window-\(UUID().uuidString).sqlite"), installationBinding: .init(value: UUID()))
        try await seed(local, range: 1...2_000)
        let source = GRDBConversationDataSource(localStore: local, requestLatestVisible: { _ in })
        let store = ConversationListStore(environment: .init(userID: "user", projections: .init(dataSource: source)))
        await store.refresh()
        #expect(store.items.count == 2_000)
        let anchor = store.items[100]
        try await seed(local, range: 2_001...4_000)
        await store.refresh()
        #expect(store.items.count == 4_000)
        #expect(store.items.contains { $0.id == anchor.id })
        let removal = try ClientSyncRecord(sequence: 4_001, sourceEventID: .init(UUID().uuidString), projectionKind: "conversation_state", payload: testPersonalSyncPayloadData(projectionKind: "conversation_state", [
            "room_id": anchor.id, "is_pinned": false, "is_archived": true, "mute_until_ms": 0, "updated_at_ms": 1_750_010_000_000, "revision": 1
        ]))
        _ = try await local.apply(.init(generation: 1, records: [removal], nextSyncToken: .init("removed"), receipt: .init("removed-receipt"), hasMore: false, capabilityProfile: "base"))
        await store.refresh()
        #expect(!store.items.contains { $0.id == anchor.id })
        await store.refresh(resetWindow: true)
        #expect(store.items.count == 3_999)
        #expect(store.items.first?.id == Self.identifier(4_000))
        try await local.close()
    }

    @Test("viewport uses intersecting geometry, not prefetched row appearance")
    func viewportGeometryAndRestorationIdentity() throws {
        let viewport = ListViewport()
        viewport.reconcile(ids: ["before", "top", "next", "prefetched"])
        viewport.resize(height: 200)
        viewport.record(id: "prefetched", position: .init(minY: 400, maxY: 450))
        #expect(viewport.anchorID == nil)
        viewport.record(id: "next", position: .init(minY: 30, maxY: 80))
        viewport.record(id: "top", position: .init(minY: -20, maxY: 30))
        viewport.record(id: "before", position: .init(minY: -70, maxY: -20))
        #expect(viewport.anchorID == "top")
        viewport.restore(to: "next")
        let old = try #require(viewport.restoration)
        viewport.restore(to: "next")
        #expect(viewport.restoration?.id == old.id)
        viewport.restore(to: "top")
        viewport.didRequestRestoration(old)
        #expect(viewport.restoration?.itemID == "top")
        viewport.didRequestRestoration(try #require(viewport.restoration))
        viewport.record(id: "top", position: .init(minY: -50, maxY: 0))
        #expect(viewport.anchorID == "next")
        viewport.reconcile(ids: ["top"])
        viewport.record(id: "next", position: .init(minY: 0, maxY: 50))
        #expect(viewport.anchorID == nil)
    }

    @Test("a disappearing old row cannot erase its replacement or override user scrolling")
    func rowOwnershipAndUserScroll() async throws {
        let viewport = ListViewport()
        viewport.reconcile(ids: ["row"])
        viewport.resize(height: 200)
        let old = UUID(), current = UUID()
        viewport.record(id: "row", position: .init(minY: 0, maxY: 50), ownerID: old)
        viewport.record(id: "row", position: .init(minY: 10, maxY: 60), ownerID: current)
        viewport.remove(id: "row", ownerID: old)
        #expect(viewport.containsVisibleRow("row"))
        viewport.restore(to: "row")
        let request = try #require(viewport.restoration)
        var scrollCalls = 0
        await viewport.performRestoration(request) { _ in
            scrollCalls += 1
            viewport.userDidBeginScrolling()
        }
        #expect(scrollCalls == 1 && viewport.restoration == nil)
        viewport.remove(id: "row", ownerID: current)
        #expect(!viewport.containsVisibleRow("row"))
    }

    @Test("滚动期间收到大量新会话保持位置，回到顶部后采用最新顺序")
    func actualListGeometryAndScrollRestoration() async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let local = try GRDBLocalSyncStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "im-app-list-layout-\(UUID().uuidString).sqlite"), installationBinding: .init(value: UUID()))
        try await seed(local, range: 1...1_000)
        let gate = ListWindowReadGate()
        let source = GatedConversationWindows(source: .init(localStore: local, requestLatestVisible: { _ in }), gate: gate)
        let store = ConversationListStore(environment: .init(userID: "user", projections: .init(dataSource: source)))
        await store.refresh()
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let presentation = ConversationSnapshotPresentation()
        let host = UIHostingController(rootView: ConversationSnapshotList(store: store, query: "", navigation: .init(), presentation: presentation))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        host.view.layoutIfNeeded()
        func list(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.contentSize.height > 2000 { return scroll }
            for child in view.subviews {
                if let scroll = list(in: child) { return scroll }
            }
            return nil
        }
        try await waitUntil { presentation.snapshot.rows.count == 1000 && list(in: host.view) != nil }
        let scroll = try #require(list(in: host.view))
        #expect(scroll.refreshControl == nil)
        let first = try #require(presentation.snapshot.rows.first?.id)
        try await seed(local, range: 1_001...2_000)
        await gate.arm()
        let refresh = Task { await store.refresh() }
        await gate.waitForRead()
        scroll.setContentOffset(.init(x: 0, y: 640 - scroll.adjustedContentInset.top), animated: false)
        do { try await waitUntil { presentation.isOrderFrozen } }
        catch { await gate.release(); throw error }
        let offset = scroll.contentOffset.y
        let oldHeight = scroll.contentSize.height
        await gate.release()
        await refresh.value
        try await waitUntil { presentation.snapshot.rows.count == 2000 && scroll.contentSize.height > oldHeight * 1.5 }
        #expect(presentation.isOrderFrozen)
        #expect(store.items.first?.id == Self.identifier(2000))
        #expect(presentation.snapshot.rows.first?.id == first)
        #expect(abs(scroll.contentOffset.y - offset) < 1)
        #expect(await gate.reads == 1)
        scroll.setContentOffset(.init(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        try await waitUntil { !presentation.isOrderFrozen && presentation.snapshot.rows.first?.id == Self.identifier(2000) }
        #expect(abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) < 1)
        window.isHidden = true
        window.rootViewController = nil
        await Task.yield()
        try await local.close()
    }

    enum ListFeed { case orderedWindow, rankedEvents }
    private struct ProbeRow: Identifiable, Equatable, Sendable {
        let id: Int
        var value: Int
    }

    @Test("a frame reconfigures only the changed visible slot in a 10,000-row list",
          arguments: [ListFeed.orderedWindow, .rankedEvents])
    func coalescedVisibleSlotUpdates(feed: ListFeed) async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var configured = [Int]()
        var firstVisible: Int?
        let configuration = FixedPositionListController<ProbeRow>.Configuration(configure: { cell, row in
            configured.append(row.value)
            var content = cell.defaultContentConfiguration()
            content.text = String(row.value)
            cell.contentConfiguration = content
        }, visibleRowsChanged: { rows, _ in firstVisible = rows.first?.row.value })
        var rows = (0..<10_000).map { ProbeRow(id: $0, value: $0) }
        let ordered = OrderedListWindow(rows)
        let ranked = RankedListViewport<ProbeRow>()
        let source: any FixedPositionViewportDataSource<ProbeRow>
        switch feed {
        case .orderedWindow: source = ordered
        case .rankedEvents:
            let engine = RankedViewportEngine<Int>()
            await engine.replace(with: rows.map(\.id))
            ranked.install(engine: engine, totalCount: rows.count, pinnedCount: 0, rows: rows)
            source = ranked
        }
        let controller = FixedPositionListController(source: source, configuration: configuration)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; controller.stop(); previousWindow?.makeKey() }
        try await waitUntil { firstVisible == 0 }
        let list = try #require(controller.view as? UICollectionView)
        let path = IndexPath(item: 0, section: 0)
        let originalCell = try #require(list.cellForItem(at: path))
        configured.removeAll()
        switch feed {
        case .orderedWindow:
            rows[0].value = -1
            ordered.replace(with: rows)
            rows[0].value = -2
            rows[9_999].value = -3
            ordered.replace(with: rows)
        case .rankedEvents:
            ranked.enqueueRealtimeUpdate(.init(id: 0, value: -1), targetPosition: nil)
            ranked.enqueueRealtimeUpdate(.init(id: 0, value: -2), targetPosition: nil)
            ranked.enqueueRealtimeUpdate(.init(id: 9_999, value: -3), targetPosition: nil)
            #expect(ranked.row(at: 9_999) == nil)
        }
        try await waitUntil { firstVisible == -2 }
        #expect(configured == [-2])
        #expect(list.cellForItem(at: path) === originalCell)
    }

    private enum LayoutWaitError: Error { case timedOut(line: Int) }
    private func waitUntil(line: Int = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw LayoutWaitError.timedOut(line: line)
    }

    private func seed(_ store: GRDBLocalSyncStore, range: ClosedRange<Int>) async throws {
        for start in stride(from: range.lowerBound, through: range.upperBound, by: 100) {
            let end = min(start + 99, range.upperBound)
            let records = try (start...end).map { value in
                try ClientSyncRecord(sequence: UInt64(value), sourceEventID: .init(UUID().uuidString), projectionKind: "room", payload: testPersonalSyncPayloadData(projectionKind: "room", [
                    "event_type": "room.created", "room_id": Self.identifier(value), "title": "Room \(value)",
                    "owner_user_id": Self.identifier(99_999), "membership_revision": 1,
                    "capacity_class": "standard",
                    "created_at_ms": 1_750_000_000_000 + value * 1_000
                ]))
            }
            _ = try await store.apply(.init(generation: 1, records: records, nextSyncToken: .init("seed-\(end)"), receipt: .init("seed-receipt-\(end)"), hasMore: false, capabilityProfile: "base"))
        }
    }

    nonisolated private static func identifier(_ value: Int) -> String {
        String(format: "00000000-0000-0000-0000-%012d", value)
    }
}
