import IMClientKit
import IMCore
import SwiftUI

extension EnvironmentValues {
    #if os(iOS)
    @Entry var messageZoomMediaID: MediaID?
    @Entry var messageZoomRow: MessageZoomRow?
    @Entry var messageZoomInteraction: MessageZoomInteraction?
    #endif
}

extension View {
    @ViewBuilder
    func messageZoomSource(_ mediaID: MediaID) -> some View {
        #if os(iOS)
        if #available(iOS 18, *) {
            modifier(MessageZoomSource(mediaID: mediaID))
        } else { self }
        #else
        self
        #endif
    }
}

#if os(iOS)
import UIKit

struct MessageZoomID: Hashable {
    let roomID: String
    let rowID: String
    let mediaID: MediaID

    func matches(_ row: MessageTimelineRow) -> Bool {
        guard row.id == rowID else { return false }
        switch row {
        case .committed(.message(let message, _)):
            return !message.isWithdrawn && message.media.contains { $0.mediaID == mediaID }
        case .pending(let pending):
            return pending.images.contains { $0.mediaID == mediaID }
        case .committed(.activity): return false
        }
    }
}

/// 每次展示和返回均重新解析可见附件。只保留业务标识，不能跨消息更新保留 Cell。
@MainActor
struct MessageZoomRow {
    let roomID: String
    let rowID: String
    let presenter: MessageZoomPresenter

    func key(_ mediaID: MediaID) -> MessageZoomID {
        MessageZoomID(roomID: roomID, rowID: rowID, mediaID: mediaID)
    }

    @available(iOS 18, *)
    func present<Detail: View>(mediaID: MediaID, store: ConversationDetailStore?,
                               @ViewBuilder content: (@escaping @MainActor () -> Void) -> Detail) {
        presenter.present(key(mediaID), store: store, content: content)
    }
}

/// 放在像素渐显效果的外层，避免 SwiftUI 将 UIKit 定位视图一起栅格化。
private struct MessageZoomSource: ViewModifier {
    let mediaID: MediaID
    @Environment(\.messageZoomRow) private var row

    func body(content: Content) -> some View {
        content
            .environment(\.messageZoomMediaID, mediaID)
            .background {
                if let row {
                    MessageZoomAnchor(key: row.key(mediaID)).allowsHitTesting(false)
                }
            }
    }
}

private struct MessageZoomAnchor: UIViewRepresentable {
    let key: MessageZoomID

    func makeUIView(context: Context) -> MessageZoomAnchorView {
        let marker = MessageZoomAnchorView()
        marker.isUserInteractionEnabled = false
        marker.isAccessibilityElement = false
        return marker
    }

    func updateUIView(_ view: MessageZoomAnchorView, context: Context) {
        view.key = key
    }

    static func dismantleUIView(_ view: MessageZoomAnchorView, coordinator: ()) {
        view.key = nil
    }
}

final class MessageZoomAnchorView: UIView {
    var key: MessageZoomID?

    static func find(_ key: MessageZoomID, in view: UIView) -> UIView? {
        guard !view.isHidden, view.alpha > 0.01 else { return nil }
        if let anchor = view as? MessageZoomAnchorView, anchor.key == key, !anchor.bounds.isEmpty {
            return anchor
        }
        for child in view.subviews {
            if let anchor = find(key, in: child) { return anchor }
        }
        return nil
    }
}

@MainActor
final class MessageZoomInteraction {
    weak var imageScroll: ConversationImageZoomView.ImageScrollView?

    var allowsDismissal: Bool {
        guard let imageScroll else { return true }
        return !imageScroll.isZooming && imageScroll.zoomScale <= imageScroll.minimumZoomScale + 0.01
    }

    func imageRect(in container: UIView) -> CGRect? {
        guard allowsDismissal, let image = imageScroll?.imageView,
              image.isDescendant(of: container), !image.bounds.isEmpty else { return nil }
        return image.convert(image.bounds, to: container)
    }
}

@MainActor
final class MessageZoomPresenter {
    weak var owner: UIViewController?
    var source: ((MessageZoomID) -> UIView?)?
    private weak var active: MessageZoomHost?

    func revalidate(in roomID: String, model: MessageTimelinePresentation) {
        guard let active else { return }
        if active.key.roomID != roomID || !model.contains(active.key) {
            active.invalidate()
        }
    }

    func detach() {
        source = nil
        owner = nil
        active?.invalidate()
    }

    @available(iOS 18, *)
    func present<Detail: View>(_ key: MessageZoomID, store: ConversationDetailStore?,
                               content: (@escaping @MainActor () -> Void) -> Detail) {
        guard active == nil, let owner, owner.viewIfLoaded?.window != nil,
              owner.presentedViewController == nil, !owner.isBeingDismissed,
              source?(key) != nil else { return }
        let interaction = MessageZoomInteraction()
        let token = UUID()
        let detail = content { [weak self] in
            guard let host = self?.active, host.token == token else { return }
            host.close()
        }
        let host = MessageZoomHost(root: AnyView(detail.environment(\.messageZoomInteraction, interaction)),
                                   key: key, token: token, store: store)
        // 保持下层时间线挂载，让新消息、撤回与访问失效仍能传递到详情。
        host.modalPresentationStyle = .overFullScreen
        host.view.backgroundColor = .black
        if !UIAccessibility.isReduceMotionEnabled {
            let options = UIViewController.Transition.ZoomOptions()
            options.alignmentRectProvider = { context in
                interaction.imageRect(in: context.zoomedViewController.view)
            }
            options.interactiveDismissShouldBegin = { context in
                context.willBegin && interaction.allowsDismissal
            }
            host.preferredTransition = .zoom(options: options) { [weak self] _ in
                self?.source?(key)
            }
        } else {
            host.modalTransitionStyle = .crossDissolve
        }
        active = host
        store?.beginMediaCover(id: token, mediaID: key.mediaID) { [weak host] in host?.invalidate() }
        owner.present(host, animated: true)
    }
}

/// 遮挡令牌跟随实际展示的控制器；手势取消或源 Cell 离屏都不结束展示。
private final class MessageZoomHost: UIHostingController<AnyView> {
    let key: MessageZoomID
    let token: UUID
    private weak var store: ConversationDetailStore?
    private var invalidated = false

    init(root: AnyView, key: MessageZoomID, token: UUID, store: ConversationDetailStore?) {
        self.key = key
        self.token = token
        self.store = store
        super.init(rootView: root)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func close() {
        guard !isBeingDismissed else { return }
        dismiss(animated: !invalidated)
    }

    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        viewIfLoaded?.isHidden = true
        if let transitionCoordinator, transitionCoordinator.animate(alongsideTransition: nil, completion: { [weak self] _ in
            self?.close()
        }) { return }
        close()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            store?.setMediaPresented(false, id: token)
            store = nil
        }
    }
}
#endif
