#if DEBUG && os(iOS)
import Foundation
import IMCore
import ProgressivePixelReveal
import SwiftUI
import UIKit

/// 用真实的消息时间线和图片查看器，隔离网络、账号和媒体文件。
struct ChatMessageZoomUITestView: View {
    @State private var withdrawn = false
    @State private var loadedHistory = false
    private static let examples: [(id: String, color: UIColor)] = [
        ("first", .systemIndigo), ("second", .systemTeal), ("withdraw", .systemOrange)
    ]

    private static let timeline: [ConversationTimelineItem] = examples.enumerated().compactMap { index, sample in
        guard let id = try? MediaID("media-\(sample.id)"),
              let presentation = try? MediaPresentation(mediaID: id, kind: .image, contentType: "image/png", byteCount: 128)
        else { return nil }
        let sequence = UInt64(index + 2)
        let message = ConversationMessageItem(
            id: sample.id, roomSequence: sequence, revision: 1, text: "",
            media: [.init(mediaID: id)], mediaPresentations: [presentation],
            createdAt: .now, isOutgoing: false, isWithdrawn: false
        )
        return .message(message, timelineSequence: sequence)
    }

    private static let thumbnails = Dictionary(uniqueKeysWithValues: examples.map { sample in
        let image = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 108)).image { canvas in
            sample.color.setFill()
            canvas.fill(canvas.format.bounds)
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: 68, y: 32, width: 44, height: 44)).fill()
        }
        return (sample.id, image)
    })

    private var snapshot: MessageTimelinePresentation.Snapshot {
        var timeline = Self.timeline.map { item -> ConversationTimelineItem in
            guard withdrawn, case .message(let message, let sequence) = item, message.id == "withdraw" else { return item }
            return .message(.init(id: message.id, roomSequence: sequence, revision: 2, text: "消息已撤回",
                                  createdAt: message.createdAt, isOutgoing: false, isWithdrawn: true),
                            timelineSequence: sequence)
        }
        if loadedHistory {
            timeline.insert(.message(.init(id: "history", revision: 1, text: "历史消息", createdAt: .distantPast,
                                           isOutgoing: false, isWithdrawn: false), timelineSequence: 1), at: 0)
        }
        return .init(timeline: timeline, pending: [], revision: (loadedHistory ? 2 : 1) + (withdrawn ? 1 : 0))
    }

    var body: some View {
        ChatTimelineScroll(snapshot: snapshot, roomID: "zoom-demo", visibleMessage: .constant(nil),
                           historical: false, focusedMessageID: .constant(nil), followsOwnSend: .constant(false),
                           latestRequest: 0, canLoadOlder: false, loadOlder: {}) {
            Color.clear.frame(height: 100)
        } row: { row in
            if case .committed(.message(let message, _)) = row {
                if let media = message.media.first, let image = Self.thumbnails[message.id] {
                    ZoomableConversationImage(image: image, loadExpanded: {
                        if message.id == "second" { loadedHistory = true }
                        if message.id == "withdraw" {
                            do { try await Task.sleep(for: .seconds(2)) } catch { return nil }
                            withdrawn = true
                        }
                        return nil
                    })
                    .frame(width: 180, height: 108)
                    .progressivePixelReveal(progress: 1, fillMode: .dissolve, colorStyle: .fullSpectrum)
                    .messageZoomSource(media.mediaID)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("im.zoom.\(message.id)")
                    .padding(8)
                } else {
                    Text(message.text).accessibilityIdentifier(message.isWithdrawn ? "im.zoom.withdrawn" : "im.zoom.history")
                }
            }
        } composer: {
            Color.clear.frame(height: 20)
        }
    }
}
#endif
