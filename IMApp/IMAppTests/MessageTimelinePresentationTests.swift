import Foundation
import SwiftUI
import Testing
@testable import IMApp

@MainActor
struct MessageTimelinePresentationTests {
    @Test func historyAndLiveUpdatesKeepStableRowIDs() {
        let model = MessageTimelinePresentation()
        let middle = activity("middle", sequence: 2)
        #expect(model.apply([middle]))
        #expect(model.apply([activity("older", sequence: 1), middle]))
        #expect(model.rows.map(\.id) == ["activity-older", "activity-middle"])
        #expect(model.apply([activity("older", sequence: 1), middle, activity("newer", sequence: 3)]))
        let updated = activity("middle", sequence: 2, kind: .systemAccountReadOnly)
        #expect(model.apply([updated, activity("newer", sequence: 3)]))
        #expect(model.rows == [updated, activity("newer", sequence: 3)].map(MessageTimelineRow.committed))
    }

    @Test func duplicateSnapshotRetainsPreviousMessagesAndRecovers() {
        let model = MessageTimelinePresentation(), item = activity("one", sequence: 1)
        #expect(model.apply([item]))
        #expect(!model.apply([item, item]))
        #expect(model.hasInvalidSnapshot)
        #expect(model.rows == [.committed(item)])
        #expect(model.apply([]))
        #expect(!model.hasInvalidSnapshot)
        #expect(model.rows.isEmpty)
    }

    @Test func pendingMessagesAppearInTimelineAndLeaveAfterConfirmation() {
        let model = MessageTimelinePresentation()
        let pending = DurableConversationSendService.Pending(id: UUID(), createdAt: .now, text: "hello", completed: 0,
            total: 0, status: "正在发送", canRetry: false, retryTitle: "重试", canCancel: false)
        #expect(model.apply([], pending: [pending]))
        #expect(model.rows == [.pending(pending)])
        #expect(model.apply([activity("confirmed", sequence: 1)]))
        #expect(model.rows.count == 1)
        #expect(model.rows.first?.id == "activity-confirmed")
    }

    @Test func identicalTextsKeepDistinctRowsWhenOneSendIsConfirmed() {
        let model = MessageTimelinePresentation()
        let first = pending(at: 10), second = pending(at: 20)
        let confirmed = ConversationTimelineItem.message(.init(id: "server-id", revision: 1,
            text: first.text, createdAt: first.createdAt, isOutgoing: true, isWithdrawn: false,
            localSendIntentID: first.id), timelineSequence: 1)
        #expect(model.apply([], pending: [first, second]))
        let identities = model.rows.map(\.id)
        let revision = model.revision
        #expect(model.apply([confirmed], pending: [first, second]))
        #expect(model.rows.map(\.id) == identities)
        #expect(model.rows == [.committed(confirmed), .pending(second)])
        #expect(model.revision == revision + 1)
        #expect(model.apply([confirmed], pending: [second]))
        #expect(model.revision == revision + 1)
    }

    @Test func failuresAreMergedAtTheirOriginalTimesInsteadOfAfterNewMessages() {
        let model = MessageTimelinePresentation()
        let old = pending(at: 50), middle = pending(at: 150), newest = pending(at: 250)
        let first = activity("first", sequence: 1, createdAt: 100)
        let second = activity("second", sequence: 2, createdAt: 200)
        #expect(model.apply([first, second], pending: [newest, old, middle]))
        #expect(model.rows == [.pending(old), .committed(first), .pending(middle), .committed(second), .pending(newest)])
        let changed = pending(id: middle.id, at: 150, status: "正在确认")
        #expect(model.apply([first, second], pending: [changed, newest, old]))
        #expect(model.rows.map(\.id) == [MessageTimelineRow.pending(old).id, first.id, MessageTimelineRow.pending(middle).id, second.id, MessageTimelineRow.pending(newest).id])
    }

    @Test func equalTimestampsAreStableAndServerOrderSurvivesClockChanges() {
        let model = MessageTimelinePresentation()
        let a = pending(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, at: 100)
        let b = pending(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, at: 100)
        let first = activity("first", sequence: 1, createdAt: 200)
        let second = activity("second", sequence: 2, createdAt: 50)
        #expect(model.apply([first, second], pending: [b, a]))
        let original = model.rows
        #expect(original == [.pending(a), .pending(b), .committed(first), .committed(second)])
        #expect(model.apply([first, second], pending: [a, b]))
        #expect(model.rows == original)
    }

    @Test func acknowledgementReplacesPendingRowInOneRendererCommit() {
        let model = MessageTimelinePresentation()
        let history = activity("history", sequence: 1, createdAt: 10)
        let send = pending(at: 20, status: "等待发送")
        #expect(model.apply([history], pending: [send]))
        let revision = model.revision
        let confirmed = activity("confirmed", sequence: 2, createdAt: 20)
        #expect(model.apply([history, confirmed]))
        #expect(model.revision == revision + 1)
        #expect(model.rows == [.committed(history), .committed(confirmed)])
        // Reapplying the same observation must not issue another renderer write.
        #expect(model.apply([history, confirmed]))
        #expect(model.revision == revision + 1)
    }

    @Test func acknowledgementAndReadUpdateShareOneCommitWithoutMovingHistory() {
        let model = MessageTimelinePresentation()
        let history = activity("history", sequence: 1, createdAt: 10)
        let failed = pending(at: 15)
        let send = pending(at: 20, status: "等待发送")
        #expect(model.apply([history], pending: [failed, send]))
        let revision = model.revision
        let changedHistory = activity("history", sequence: 1, kind: .systemAccountReadOnly, createdAt: 10)
        let confirmed = activity("confirmed", sequence: 2, createdAt: 20)
        #expect(model.apply([changedHistory, confirmed], pending: [failed]))
        #expect(model.revision == revision + 1)
        #expect(model.rows == [.committed(changedHistory), .pending(failed), .committed(confirmed)])
    }

    @Test func invalidHandoffDoesNotRemoveVisiblePendingRow() {
        let model = MessageTimelinePresentation()
        let send = pending(at: 20)
        #expect(model.apply([], pending: [send]))
        let revision = model.revision
        let confirmed = activity("confirmed", sequence: 1, createdAt: 20)
        #expect(!model.apply([confirmed, confirmed]))
        #expect(model.revision == revision)
        #expect(model.rows == [.pending(send)])
        #expect(model.apply([confirmed]))
        #expect(model.revision == revision + 1)
    }

    @Test func historyReceivedDuringDecelerationKeepsEditsAndUsesLatestPageAtIdle() {
        var buffer = ChatHistoryBuffer()
        let current = MessageTimelineRow.committed(activity("current", sequence: 10))
        let changed = MessageTimelineRow.committed(activity("current", sequence: 10, kind: .systemAccountReadOnly))
        let older = MessageTimelineRow.committed(activity("older", sequence: 1))
        let newer = MessageTimelineRow.committed(activity("newer", sequence: 11))
        #expect(buffer.stage([older, current], previousFirst: current.id, deferPrefix: true).rows == [current])
        #expect(buffer.stage([older, changed, newer], previousFirst: current.id, deferPrefix: true).rows == [changed, newer])
        #expect(buffer.take() == [older, changed, newer])
        #expect(buffer.take() == nil)
        _ = buffer.stage([older, current], previousFirst: current.id, deferPrefix: true)
        _ = buffer.stage([newer], previousFirst: current.id, deferPrefix: false)
        #expect(buffer.take() == nil)
    }

    @Test func retainedAnchorUsesClippedRowWhenTheViewportFitsInsideOneMessage() throws {
        let frames = ["expired": CGRect(x: 0, y: 0, width: 350, height: 48),
                      "long": CGRect(x: 0, y: -50, width: 350, height: 800)]
        let anchor = try #require(ChatReadingAnchor.capture(frames: frames, height: 600, retained: ["long"]))
        #expect(anchor.id == "long" && anchor.top == -50 && anchor.alignment.y == 0.25)
    }

    private func pending(id: UUID = UUID(), at timestamp: TimeInterval, status: String = "发送失败") -> DurableConversationSendService.Pending {
        .init(id: id, createdAt: Date(timeIntervalSince1970: timestamp), text: "body", completed: 0,
            total: 0, status: status, canRetry: true, retryTitle: "重新发送", canCancel: true)
    }

    private func activity(_ id: String, sequence: UInt64,
                          kind: ConversationTimelineItem.Activity.Kind = .directMessageRestricted, createdAt: TimeInterval = 0) -> ConversationTimelineItem {
        .activity(.init(id: id, timelineSequence: sequence, kind: kind, createdAt: Date(timeIntervalSince1970: createdAt)))
    }
}

private extension MessageTimelinePresentation {
    func apply(_ items: [ConversationTimelineItem], pending: [DurableConversationSendService.Pending] = []) -> Bool {
        guard let next = prepare(items, pending: pending) else { return false }
        publish(next)
        return true
    }
}
