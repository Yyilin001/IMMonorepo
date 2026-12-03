import SwiftUI
import UIKit

extension ScrollGeometry {
    /// The visible rect includes the safe areas through which the timeline can now scroll.
    var v2ChatPointsFromBottom: CGFloat {
        contentSize.height + contentInsets.bottom - visibleRect.maxY
    }
}

extension View {
    /// Leave the bottom scroll edge unshaded behind the glass. Navigation keeps its own top edge.
    @ViewBuilder func v2FloatingComposerScrollEdge() -> some View {
        if #available(iOS 26, *) {
            scrollEdgeEffectHidden(true, for: .bottom)
        } else {
            self
        }
    }
}

/// Keeps attachments, reply context and the input bar on the same margins.
struct V2MessageComposerPanel<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .background(V2KeyboardDismissal.PreservedRegion())
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: 800)
            .frame(maxWidth: .infinity)
    }
}

struct V2MessageComposerBar<Content: View>: View {
    enum SendState { case unavailable, ready, saving }

    let sendState: SendState
    let sendIdentifier: String
    let onSend: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        let controls = HStack(alignment: .bottom, spacing: 0) {
            content()
            Button(action: onSend) {
                ZStack {
                    Circle()
                        .fill(Color(red: 0.17, green: 0.37, blue: 0.96))
                        .frame(width: 34, height: 34)
                    if sendState == .saving {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .opacity(sendState == .unavailable ? 0.45 : 1)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sendState != .ready)
            .accessibilityLabel(sendState == .saving ? "正在保存消息" : "发送")
            .accessibilityIdentifier(sendIdentifier)
        }
        .padding(4)
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        if #available(iOS 26, *) {
            controls.glassEffect(.regular, in: shape)
        } else {
            controls.background(.regularMaterial, in: shape)
        }
    }
}

struct V2ComposerTextInput: View {
    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    let accessibilityHint: String

    var body: some View {
        TextField(placeholder, text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .scrollContentBackground(.hidden)
            .font(.body)
            .lineLimit(1...5)
            .padding(.vertical, 11)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(accessibilityHint)
    }
}

/// A native menu anchor keeps its hit target and accessibility frame while the field grows.
struct V2ComposerOptionsButton: UIViewRepresentable {
    struct Display: Equatable {
        let canAttach: Bool
        let isImporting: Bool
        let mentionsTitle: String?
    }

    enum Action { case photos, file, mentions }
    let display: Display
    let onSelect: (Action) -> Void

    @MainActor final class Coordinator {
        var display: Display?
        var onSelect: ((Action) -> Void)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        var config = UIButton.Configuration.plain()
        config.contentInsets = .zero
        config.baseForegroundColor = .label
        config.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20))
        button.configuration = config
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        button.accessibilityIdentifier = "v2.message.composer.options"
        button.accessibilityLabel = "消息附件与提及"
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        guard coordinator.display != display else { return }
        coordinator.display = display
        button.configuration?.showsActivityIndicator = display.isImporting
        button.accessibilityValue = display.isImporting ? "正在准备图片" : nil

        func item(_ action: Action, _ title: String, _ symbol: String, _ id: String, enabled: Bool = true) -> UIAction {
            let item = UIAction(title: title, image: UIImage(systemName: symbol), attributes: enabled ? [] : .disabled) {
                [weak coordinator] _ in coordinator?.onSelect?(action)
            }
            item.accessibilityIdentifier = id
            return item
        }
        var items = [
            item(.photos, "照片", "photo.on.rectangle", "v2.message.photo.add", enabled: display.canAttach),
            item(.file, "文件", "paperclip", "v2.message.attachment.add", enabled: display.canAttach)
        ]
        if let title = display.mentionsTitle {
            items.append(item(.mentions, title, "at", "v2.message.mentions.toggle"))
        }
        button.menu = UIMenu(children: items)
    }

    static func dismantleUIView(_ button: UIButton, coordinator: Coordinator) {
        coordinator.onSelect = nil
        button.menu = nil
    }
}
