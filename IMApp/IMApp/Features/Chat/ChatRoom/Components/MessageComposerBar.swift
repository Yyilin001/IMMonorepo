import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@available(iOS 18, macOS 15, *)
extension ScrollGeometry {
    /// The visible rect includes the safe areas through which the timeline can now scroll.
    var chatPointsFromBottom: CGFloat {
        contentSize.height + contentInsets.bottom - visibleRect.maxY
    }
}

extension View {
    /// Leave the bottom scroll edge unshaded behind the glass. Navigation keeps its own top edge.
    @ViewBuilder func floatingComposerScrollEdge() -> some View {
        if #available(iOS 26, macOS 26, *) {
            scrollEdgeEffectHidden(true, for: .bottom)
        } else {
            self
        }
    }
}

/// Keeps attachments, reply context and the input bar on the same margins.
struct MessageComposerPanel<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .background(KeyboardDismissal.PreservedRegion())
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: 800)
            .frame(maxWidth: .infinity)
    }
}

struct MessageComposerBar<Content: View>: View {
    enum SendState { case unavailable, ready, saving }

    let sendState: SendState
    let sendIdentifier: String
    let onSend: () -> Void
    private let content: Content
    @State private var isHoveringSend = false

    init(sendState: SendState, sendIdentifier: String, onSend: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.sendState = sendState
        self.sendIdentifier = sendIdentifier
        self.onSend = onSend
        self.content = content()
    }

    var body: some View {
        let buttonDiameter: CGFloat = 34
        let hitSize: CGFloat = 44
        let cornerRadius: CGFloat = 28
        let iconSize: CGFloat = 18
        let controls = HStack(alignment: .bottom, spacing: 2) {
            content
            Button(action: onSend) {
                ZStack {
                    Circle()
                        .fill(Color(red: 0.17, green: 0.37, blue: 0.96)
                            .opacity(isHoveringSend && sendState == .ready ? 0.88 : 1.0))
                        .frame(width: buttonDiameter, height: buttonDiameter)
                    if sendState == .saving {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .opacity(sendState == .unavailable ? 0.40 : 1)
                .frame(width: hitSize, height: hitSize)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringSend = $0 }
            .disabled(sendState != .ready)
            .help("发送（Return；Shift+Return 换行）")
            .accessibilityLabel(sendState == .saving ? "正在保存消息" : "发送")
            .accessibilityIdentifier(sendIdentifier)
        }
        .padding(4)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26, macOS 26, *) {
            controls.glassEffect(.regular, in: shape)
        } else {
            controls.background(.regularMaterial, in: shape)
        }
    }
}

struct ComposerTextInput: View {
    @Environment(\.isCompactHeightWindow) private var isCompactHeightWindow
    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    let accessibilityHint: String
    var onSubmit: (() -> Void)? = nil

    var body: some View {
        let field = TextField(placeholder, text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .scrollContentBackground(.hidden)
            .font(.body)
            .lineLimit(1...DuoLayoutMetrics.composerMaxLineLimit(isCompactHeight: isCompactHeightWindow))
            .padding(.vertical, 11)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(accessibilityHint)

        #if os(macOS)
        if let onSubmit {
            field.onKeyPress(keys: [.return]) { press in
                // 尊重中文/日文等 IME 组字态：存在未确认候选词时不拦截回车键。
                if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
                   textView.hasMarkedText() {
                    return .ignored
                }
                if press.modifiers.contains(.shift) || press.modifiers.contains(.option) {
                    return .ignored
                }
                onSubmit()
                return .handled
            }
        } else {
            field
        }
        #else
        field
        #endif
    }
}

/// A native menu anchor keeps its hit target and accessibility frame while the field grows.
#if canImport(UIKit)
struct ComposerOptionsButton: UIViewRepresentable {
    struct Display: Equatable {
        let canAttach: Bool
        let isImporting: Bool
        let mentionsTitle: String?
    }

    enum Action { case photos, originalPhotos, camera, file, mentions }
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
        button.accessibilityIdentifier = "im.message.composer.options"
        button.accessibilityLabel = "消息附件与提及"
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        guard coordinator.display != display else { return }
        coordinator.display = display
        button.configuration?.showsActivityIndicator = display.isImporting
        button.accessibilityValue = display.isImporting ? "正在准备照片或视频" : nil

        func item(_ action: Action, _ title: String, _ symbol: String, _ id: String, enabled: Bool = true) -> UIAction {
            let item = UIAction(title: title, image: UIImage(systemName: symbol), attributes: enabled ? [] : .disabled) {
                [weak coordinator] _ in coordinator?.onSelect?(action)
            }
            item.accessibilityIdentifier = id
            return item
        }
        var items = [
            item(.photos, "照片与视频 · 标准画质", "photo.on.rectangle", "im.message.photo.add", enabled: display.canAttach),
            item(.originalPhotos, "照片与视频 · 原文件", "photo.badge.checkmark", "im.message.photo.original", enabled: display.canAttach)
        ]
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            items.append(item(.camera, "拍摄", "camera", "im.message.camera.open", enabled: display.canAttach))
        }
        items.append(item(.file, "文件", "paperclip", "im.message.attachment.add", enabled: display.canAttach))
        if let title = display.mentionsTitle {
            items.append(item(.mentions, title, "at", "im.message.mentions.toggle"))
        }
        button.menu = UIMenu(children: items)
    }

    static func dismantleUIView(_ button: UIButton, coordinator: Coordinator) {
        coordinator.onSelect = nil
        button.menu = nil
    }
}
#else
struct ComposerOptionsButton: View {
    struct Display: Equatable {
        let canAttach: Bool
        let isImporting: Bool
        let mentionsTitle: String?
    }

    enum Action { case photos, originalPhotos, camera, file, mentions }
    let display: Display
    let onSelect: (Action) -> Void
    @State private var isHovering = false

    var body: some View {
        Menu {
            Button("照片与视频", systemImage: "photo.on.rectangle") { onSelect(.photos) }
                .disabled(!display.canAttach)
                .accessibilityIdentifier("im.message.photo.add")
            Button("照片与视频 · 原文件", systemImage: "photo.badge.checkmark") { onSelect(.originalPhotos) }
                .disabled(!display.canAttach)
                .accessibilityIdentifier("im.message.photo.original")
            Button("文件", systemImage: "paperclip") { onSelect(.file) }
                .disabled(!display.canAttach)
                .accessibilityIdentifier("im.message.attachment.add")
            if let title = display.mentionsTitle {
                Button(title, systemImage: "at") { onSelect(.mentions) }
                    .accessibilityIdentifier("im.message.mentions.toggle")
            }
        } label: {
            Group {
                if display.isImporting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 20))
                        .foregroundStyle(.primary)
                }
            }
            .frame(width: 44, height: 44)
            .background(
                Circle()
                    .fill(isHovering ? Color.primary.opacity(0.08) : Color.clear)
                    .frame(width: 34, height: 34)
            )
            .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovering = $0 }
        .help("添加附件或提及成员")
        .accessibilityIdentifier("im.message.composer.options")
        .accessibilityLabel("消息附件与提及")
    }
}
#endif
