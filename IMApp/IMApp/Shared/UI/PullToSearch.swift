import SwiftUI

/// 只接受手指拖动期间的顶部越界量。到达阈值后留一点回收余量，避免松手时反复切换。
enum SearchPull: Equatable {
    case idle
    case dragging(CGFloat)
    case armed

    static let threshold: CGFloat = 64

    var distance: CGFloat {
        switch self {
        case .idle: 0
        case .dragging(let distance): distance
        case .armed: Self.threshold
        }
    }

    mutating func begin(topOffset: CGFloat) {
        // 从列表中间快速滑回顶部时，沿用正常的惯性滚动。
        self = topOffset <= 1 ? .dragging(0) : .idle
    }

    mutating func update(_ overscroll: CGFloat) {
        guard self != .idle else { return }
        let target = self == .armed ? Self.threshold - 10 : Self.threshold
        self = overscroll >= target ? .armed : .dragging(max(0, overscroll))
    }

    mutating func release() -> Bool {
        defer { self = .idle }
        return self == .armed
    }
}

/// 只挂到原始列表上，避免结果页的第二个滚动视图参与手势判断。
struct SearchPullObserver: ViewModifier {
    let enabled: Bool
    let present: () -> Void
    @State private var pull = SearchPull.idle
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, *) {
            content
                .scrollBounceBehavior(.always, axes: .vertical)
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    min(SearchPull.threshold, max(0, -geometry.contentOffset.y - geometry.contentInsets.top))
                } action: { _, distance in
                    if enabled { pull.update(distance) }
                }
                .onScrollPhaseChange { old, new, context in
                    guard enabled, scenePhase == .active else { return }
                    if new == .interacting {
                        pull.begin(topOffset: context.geometry.contentOffset.y + context.geometry.contentInsets.top)
                    } else if old == .interacting && (new == .decelerating || new == .idle) {
                        let geometry = context.geometry
                        pull.update(-geometry.contentOffset.y - geometry.contentInsets.top)
                        if pull.release() { present() }
                    } else {
                        pull = .idle
                    }
                }
                .overlay(alignment: .top) {
                    if pull.distance > 0 {
                        SearchPullHint(pull: pull)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .sensoryFeedback(.impact(weight: .light), trigger: pull == .armed) { _, ready in ready }
                .onChange(of: enabled) { _, _ in pull = .idle }
                .onChange(of: scenePhase) { _, _ in pull = .idle }
                .onDisappear { pull = .idle }
        } else {
            content
        }
    }
}

private struct SearchPullHint: View {
    let pull: SearchPull
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ready = pull == .armed
        let progress = pull.distance / SearchPull.threshold
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .scaleEffect(reduceMotion ? 1 : 0.82 + 0.18 * progress)
            Text(ready ? "松开搜索" : "下拉搜索")
                .contentTransition(.opacity)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(ready ? .primary : .secondary)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: ready)
        .frame(maxWidth: .infinity)
        .frame(height: pull.distance)
        .opacity(min(1, max(0, (pull.distance - 12) / 28)))
    }
}

/// 使用同一个列表承载滚动和搜索结果，切换时保留会话快照和联系人视口。
struct PullToSearch<Content: View>: View {
    @Binding var text: String
    @Binding var isPresented: Bool
    let prompt: String
    let guidance: String
    let identifier: String
    @ViewBuilder let content: (SearchPullObserver) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl

    private var needsButton: Bool {
        #if os(iOS)
        if #available(iOS 18, *) { return voiceOver || switchControl }
        #endif
        return true
    }

    var body: some View {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let active = isPresented || !empty
        let showGuidance = active && empty
        VStack(spacing: 0) {
            if active {
                searchBar
                    .transition(reduceMotion ? .opacity : .offset(y: -8).combined(with: .opacity))
            } else if needsButton {
                Button(prompt, systemImage: "magnifyingglass") { isPresented = true }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier(identifier + ".open")
            }
            content(SearchPullObserver(enabled: !active) { isPresented = true })
                .opacity(showGuidance ? 0 : 1)
                .allowsHitTesting(!showGuidance)
                .accessibilityHidden(showGuidance)
                .overlay {
                    if showGuidance {
                        ContentUnavailableView(prompt, systemImage: "magnifyingglass", description: Text(guidance))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .pageSurface()
                            .transition(.opacity)
                    }
                }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: active)
    }

    private var searchBar: some View {
        #if os(iOS)
        HStack(spacing: 0) {
            SystemListSearchBar(text: $text, prompt: prompt, identifier: identifier)
            Button {
                KeyboardDismissal.dismiss()
                text = ""
                isPresented = false
            } label: {
                Text("取消")
                    .fixedSize()
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier(identifier + ".cancel")
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        #else
        InlineSearchBar(text: $text, isActive: $isPresented, prompt: prompt, identifier: identifier)
        #endif
    }
}
