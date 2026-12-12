import SwiftUI

struct ConversationSwipeSelection: Equatable {
    let roomID: String
    let edge: HorizontalEdge
}

struct ConversationSwipeContainer: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 27, macOS 27, *) { content.swipeActionsContainer() }
        else { content }
    }
}

struct ConversationRowSwipe: ViewModifier {
    let item: ConversationListItem
    @Binding var selection: ConversationSwipeSelection?
    let perform: @MainActor (ConversationSwipeAction) async -> Void

    @Environment(\.layoutDirection) private var direction
    @GestureState private var translation: CGFloat = 0
    @ScaledMetric(relativeTo: .body) private var actionWidth: CGFloat = 74
    private var edge: HorizontalEdge? { selection?.roomID == item.id ? selection?.edge : nil }
    private var sign: CGFloat { direction == .rightToLeft ? -1 : 1 }
    private var pinTitle: String { item.isPinned ? "取消置顶" : "置顶" }
    private var pinIcon: String { item.isPinned ? "pin.slash" : "pin" }
    private var archiveTitle: String { item.isArchived ? "取消隐藏" : "隐藏" }
    private var isMuted: Bool { item.muteUntil.map { $0 > .now } == true }
    private var muteTitle: String { isMuted ? "恢复提醒" : "免打扰" }

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 27, macOS 27, *) {
            content.swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button(pinTitle, systemImage: pinIcon) { invoke(.pin(!item.isPinned)) }.tint(.orange)
            }.swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(archiveTitle, systemImage: "eye.slash") { invoke(.archive(!item.isArchived)) }.tint(.indigo)
                Button(muteTitle, systemImage: "bell.slash") { invoke(.mute(!isMuted)) }.tint(.gray)
            }
        } else {
            let base: CGFloat = edge == .leading ? actionWidth : (edge == .trailing ? -2 * actionWidth : 0)
            let offset = min(actionWidth, max(-2 * actionWidth, base + translation))
            ZStack {
                if offset > 0 {
                    HStack(spacing: 0) {
                        action(pinTitle, icon: pinIcon, color: .orange, intent: .pin(!item.isPinned))
                        Spacer(minLength: 0)
                    }
                } else if offset < 0 {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        action(muteTitle, icon: "bell.slash", color: .gray, intent: .mute(!isMuted))
                        action(archiveTitle, icon: "eye.slash", color: .indigo, intent: .archive(!item.isArchived))
                    }
                }
                content
                    .frame(maxWidth: .infinity)
                    .background(VisualStyle.canvas)
                    .offset(x: sign * offset)
                    .accessibilityAction(named: Text(pinTitle)) { invoke(.pin(!item.isPinned)) }
                    .accessibilityAction(named: Text(archiveTitle)) { invoke(.archive(!item.isArchived)) }
                    .accessibilityAction(named: Text(muteTitle)) { invoke(.mute(!isMuted)) }
            }
            .clipped()
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 15)
                .updating($translation) { value, state, _ in
                    if abs(value.translation.width) > 1.25 * abs(value.translation.height) {
                        state = sign * value.translation.width
                    }
                }
                .onEnded { value in
                    let dx = sign * value.translation.width
                    guard abs(dx) >= 30, abs(dx) > 1.25 * abs(value.translation.height) else { return }
                    let newEdge: HorizontalEdge? = dx > 0 ? (edge == .trailing ? nil : .leading) : (edge == .leading ? nil : .trailing)
                    withAnimation(.easeOut(duration: 0.17)) {
                        selection = newEdge.map { .init(roomID: item.id, edge: $0) }
                    }
                })
            .onDisappear { if selection?.roomID == item.id { selection = nil } }
        }
    }

    private func invoke(_ action: ConversationSwipeAction) {
        selection = nil
        Task { await perform(action) }
    }

    private func action(_ title: String, icon: String, color: Color, intent: ConversationSwipeAction) -> some View {
        Button {
            invoke(intent)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).accessibilityHidden(true)
                Text(title).font(.caption)
            }
            .frame(width: actionWidth).frame(maxHeight: .infinity)
            .foregroundStyle(.white).background(color)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }
}

/// A tap recognizer fails when a horizontal drag takes ownership of the row.
struct ConversationRowButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ConversationRowButtonBody(configuration: configuration)
    }
}

private struct ConversationRowButtonBody: View {
    let configuration: PrimitiveButtonStyleConfiguration
    @State private var isHovering = false

    var body: some View {
        configuration.label
            #if os(macOS)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovering ? Color.primary.opacity(0.05) : Color.clear)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            )
            .onHover { isHovering = $0 }
            #endif
            .onTapGesture { configuration.trigger() }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { configuration.trigger() }
    }
}
