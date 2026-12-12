#if os(iOS)
import IMClientKit
import IMCore
import Testing
import UIKit
@testable import IMApp

@MainActor
struct MessageZoomTests {
    @Test func sourceSurvivesAcknowledgementAndPrependingButNotWithdrawal() throws {
        let model = MessageTimelinePresentation()
        let media = MediaID(uuid: UUID())
        let pending = DurableConversationSendService.Pending(id: UUID(), createdAt: .now, text: "",
            completed: 1, total: 1, status: "正在确认", canRetry: false, retryTitle: "重试", canCancel: false,
            images: [.init(jobID: UUID(), mediaID: media, dimensions: try .init(width: 200, height: 100))])
        let key = MessageZoomID(roomID: "room", rowID: MessageTimelineRow.pending(pending).id, mediaID: media)
        model.publish([.pending(pending)])
        #expect(model.contains(key))

        let info = try MediaPresentation(mediaID: media, kind: .image, contentType: "image/jpeg", byteCount: 128)
        func row(_ id: String, intent: UUID? = nil, withdrawn: Bool = false) -> MessageTimelineRow {
            .committed(.message(.init(id: id, revision: withdrawn ? 2 : 1, text: "",
                media: [.init(mediaID: media)], mediaPresentations: [info], createdAt: .now,
                isOutgoing: true, isWithdrawn: withdrawn, localSendIntentID: intent), timelineSequence: 1))
        }
        let earlier = row("earlier")
        model.publish([earlier, row("confirmed", intent: pending.id)])
        #expect(model.contains(key))
        #expect(!model.contains(.init(roomID: key.roomID, rowID: key.rowID, mediaID: .init(uuid: UUID()))))
        model.publish([earlier, row("confirmed", intent: pending.id, withdrawn: true)])
        #expect(!model.contains(key))
        model.publish([earlier])
        #expect(!model.contains(key))
    }

    @Test func reusedViewsOnlyResolveTheVisibleMatchingAttachment() {
        let key = MessageZoomID(roomID: "room", rowID: "row", mediaID: .init(uuid: UUID()))
        let root = UIView()
        let container = UIView()
        let sibling = MessageZoomAnchorView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
        let source = MessageZoomAnchorView(frame: sibling.frame)
        root.addSubview(sibling)
        root.addSubview(container)
        container.addSubview(source)
        sibling.key = .init(roomID: key.roomID, rowID: key.rowID, mediaID: .init(uuid: UUID()))
        source.key = key
        #expect(MessageZoomAnchorView.find(key, in: root) === source)
        container.isHidden = true
        #expect(MessageZoomAnchorView.find(key, in: root) == nil)
        container.isHidden = false
        source.key = .init(roomID: "other", rowID: key.rowID, mediaID: key.mediaID)
        #expect(MessageZoomAnchorView.find(key, in: root) == nil)
        source.key = .init(roomID: key.roomID, rowID: "reused", mediaID: key.mediaID)
        #expect(MessageZoomAnchorView.find(key, in: root) == nil)
    }

    @Test func enlargedImageOwnsTheDragUntilItReturnsToFit() {
        let interaction = MessageZoomInteraction()
        let scroll = ConversationImageZoomView.ImageScrollView()
        let coordinator = ConversationImageZoomView.Coordinator()
        scroll.delegate = coordinator
        scroll.frame = CGRect(x: 0, y: 0, width: 200, height: 400)
        scroll.imageView.image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 40)).image { _ in }
        scroll.resetImageLayout()
        interaction.imageScroll = scroll
        #expect(interaction.allowsDismissal)
        scroll.zoomScale = 2
        #expect(!interaction.allowsDismissal)
        scroll.zoomScale = scroll.minimumZoomScale
        #expect(interaction.allowsDismissal)
    }
}
#endif
