import SwiftUI

/// iPhone Duo 折叠屏与多形态窗口的纯计算布局策略。
///
/// 独立为无状态纯函数，便于在所有平台上复用并编写确定性单测。
enum DuoLayoutMetrics {
    /// 启用两栏分栏的最小容器宽度阈值：
    /// - iPhone Duo 外屏（466×678 pt）与内屏竖屏展开（669×951 pt）均回退单栏；
    /// - iPhone Duo 内屏横屏展开（951×669 pt）、iPad 横竖屏大窗及 macOS 启用两栏分栏。
    static let splitWidthThreshold: CGFloat = 760

    /// 视为“短高窗口”的高度阈值（覆盖 iPhone Duo 678 pt 外屏、669 pt 横屏内屏及传统横屏 iPhone）。
    static let compactHeightThreshold: CGFloat = 700

    static func layoutMode(
        isRegularHorizontal: Bool,
        containerWidth: CGFloat,
        hasSystemVerticalBar: Bool
    ) -> RootNavigationStore.LayoutMode {
        #if os(macOS)
            return .split
        #else
            guard isRegularHorizontal, !hasSystemVerticalBar else { return .compact }
            guard containerWidth > 0 else { return .compact }
            return containerWidth >= splitWidthThreshold ? .split : .compact
        #endif
    }

    static func splitSidebarWidths(for containerWidth: CGFloat) -> (min: CGFloat, ideal: CGFloat, max: CGFloat) {
        if containerWidth > 0 && containerWidth < 1000 {
            return (min: 268, ideal: 356, max: 356)
        }
        return (min: 280, ideal: 356, max: 400)
    }

    static func isCompactHeight(containerHeight: CGFloat, isCompactVerticalSizeClass: Bool) -> Bool {
        isCompactVerticalSizeClass || (containerHeight > 0 && containerHeight < compactHeightThreshold)
    }

    static func composerMaxLineLimit(isCompactHeight: Bool) -> Int {
        isCompactHeight ? 3 : 5
    }

    static func mediaBubbleMaxHeight(containerHeight: CGFloat) -> CGFloat {
        guard containerHeight > 0 && containerHeight < compactHeightThreshold else { return 320 }
        return min(240, max(160, (containerHeight * 0.36).rounded()))
    }
}

/// 跨版本封装的铰链姿态模型（iOS 27.1+ 映射自 `DeviceHinge`，旧系统保持 `.unavailable`）。
enum DuoHingePosture: Equatable, Sendable {
    case unavailable
    case closed
    case partiallyOpen(degrees: Double)
    case fullyOpen

    var isPartiallyOpen: Bool {
        if case .partiallyOpen = self { return true }
        return false
    }
}

/// 窗口尺寸与短高窗口环境值，供输入框、图片/视频气泡等深层子视图无感自适应。
private struct IMWindowSizeKey: EnvironmentKey {
    static let defaultValue: CGSize = .zero
}

private struct IMCompactHeightWindowKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var imWindowSize: CGSize {
        get { self[IMWindowSizeKey.self] }
        set { self[IMWindowSizeKey.self] = newValue }
    }

    var isCompactHeightWindow: Bool {
        get { self[IMCompactHeightWindowKey.self] }
        set { self[IMCompactHeightWindowKey.self] = newValue }
    }
}

#if os(iOS)
/// 读取 iOS 27.1+ 系统垂直栏状态（旧系统返回 false），避免双垂直栏叠加。
@available(iOS 27.1, *)
private struct DuoVerticalBarEdgeReader<Content: View>: View {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    let content: (Bool) -> Content

    var body: some View {
        content(toolbarVerticalEdge != nil)
    }
}
#endif

/// 跨版本探测系统是否启用了 iPhone Duo 垂直栏。
struct DuoSystemVerticalBarScope<Content: View>: View {
    private let content: (Bool) -> Content

    init(@ViewBuilder content: @escaping (Bool) -> Content) {
        self.content = content
    }

    var body: some View {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                DuoVerticalBarEdgeReader(content: content)
            } else {
                content(false)
            }
        #else
            content(false)
        #endif
    }
}

/// 监听当前窗口实际物理尺寸（替代 `UIScreen.main`）。
///
/// iOS 上直接读取所属 `UIWindow.bounds.size`，彻底免疫软件键盘弹出导致的内容区高度收缩；
/// macOS 上使用窗口根视图 `onGeometryChange`。
private struct WindowSizeObserverModifier: ViewModifier {
    let onChange: (CGSize) -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
        content.background(
            UIWindowBoundsObserver(onChange: onChange)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
        #else
        if #available(macOS 15.0, *) {
            content.onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { _, newSize in
                onChange(newSize)
            }
        } else {
            content.background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { onChange(proxy.size) }
                        .onChange(of: proxy.size) { _, newSize in onChange(newSize) }
                }
            }
        }
        #endif
    }
}

#if os(iOS)
private struct UIWindowBoundsObserver: UIViewRepresentable {
    let onChange: (CGSize) -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        uiView.onChange = onChange
        uiView.reportWindowBoundsIfNeeded()
    }

    final class ObserverView: UIView {
        var onChange: ((CGSize) -> Void)?
        private var lastReportedSize: CGSize = .zero
        private var boundsObservation: NSKeyValueObservation?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            boundsObservation?.invalidate()
            boundsObservation = nil
            if let window {
                boundsObservation = window.observe(\.bounds, options: [.initial, .new]) { [weak self] win, _ in
                    let size = win.bounds.size
                    Task { @MainActor [weak self] in
                        self?.report(size)
                    }
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportWindowBoundsIfNeeded()
        }

        func reportWindowBoundsIfNeeded() {
            guard let size = window?.bounds.size, size.width > 0, size.height > 0 else { return }
            report(size)
        }

        private func report(_ size: CGSize) {
            guard size.width > 0, size.height > 0 else { return }
            guard abs(size.width - lastReportedSize.width) > 0.5
                    || abs(size.height - lastReportedSize.height) > 0.5 else { return }
            lastReportedSize = size
            onChange?(size)
        }
    }
}
#endif

/// 面向半折叠（桌立/悬停态）的上下分区媒体容器：
/// - 普通全屏态：直接全画幅展示主媒体内容；
/// - iPhone Duo 半折叠或存在水平折痕预留区（`ReservedRegion.Kind.division`）时：
///   使用 iOS 27.1 `ArrangementView` + `.arrangementViewStyle(.split.axes(.vertical))`
///   将主媒体置于上半屏、桌立控制区置于下半屏，避开折痕遮挡。
struct DuoTabletopMediaContainer<Primary: View, Secondary: View>: View {
    private let primary: () -> Primary
    private let secondary: () -> Secondary

    @State private var hingePosture: DuoHingePosture = .unavailable
    @State private var hasHorizontalDivisionRegion = false

    init(
        @ViewBuilder primary: @escaping () -> Primary,
        @ViewBuilder secondary: @escaping () -> Secondary
    ) {
        self.primary = primary
        self.secondary = secondary
    }

    private var prefersTabletopSplit: Bool {
        hingePosture.isPartiallyOpen || hasHorizontalDivisionRegion
    }

    var body: some View {
        content
            .duoObserveHinge($hingePosture)
            .duoObserveHorizontalDivisionRegion($hasHorizontalDivisionRegion)
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
            if #available(iOS 27.1, *), prefersTabletopSplit {
                ArrangementView {
                    primary()
                } secondary: {
                    secondary()
                }
                .arrangementViewStyle(.split.axes(.vertical))
            } else {
                primary()
            }
        #else
            primary()
        #endif
    }
}

extension View {
    func observeIMWindowSize(_ onChange: @escaping (CGSize) -> Void) -> some View {
        modifier(WindowSizeObserverModifier(onChange: onChange))
    }

    /// 根 Tab 容器在 iOS 27.1+ 系统垂直栏空间受限时优先保留 TabBar 入口可见。
    @ViewBuilder
    func duoRootVerticalBarCompression() -> some View {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                toolbarVerticalCompressionBehavior(.prefersTabBar)
            } else {
                self
            }
        #else
            self
        #endif
    }

    /// 沉浸式全屏媒体查看、视频播放与相机拍摄禁用系统垂直栏，维持稳定水平画幅。
    @ViewBuilder
    func duoDisableVerticalBar() -> some View {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                toolbarVerticalBehavior(.disabled)
            } else {
                self
            }
        #else
            self
        #endif
    }

    /// 监听 iPhone Duo 铰链状态变化（iOS 27.1+）。
    @ViewBuilder
    func duoObserveHinge(_ posture: Binding<DuoHingePosture>) -> some View {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                onHingeChange { _, newContext in
                    guard let hinge = newContext.hinge else {
                        posture.wrappedValue = .unavailable
                        return
                    }
                    switch hinge.status {
                    case .closed:
                        posture.wrappedValue = .closed
                    case .partiallyOpen:
                        posture.wrappedValue = .partiallyOpen(degrees: hinge.angle.degrees)
                    case .fullyOpen:
                        posture.wrappedValue = .fullyOpen
                    default:
                        posture.wrappedValue = .unavailable
                    }
                }
            } else {
                self
            }
        #else
            self
        #endif
    }

    /// 监听是否存在水平方向的折叠分区预留区（`ReservedRegion.Kind.division`，iOS 27.1+）。
    @ViewBuilder
    func duoObserveHorizontalDivisionRegion(_ isActive: Binding<Bool>) -> some View {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                onGeometryChange(for: Bool.self) { proxy in
                    proxy.reservedRegions(kind: .division).contains { region in
                        region.isActive && region.frame.width > region.frame.height
                    }
                } action: { _, active in
                    isActive.wrappedValue = active
                }
            } else {
                self
            }
        #else
            self
        #endif
    }
}

extension ToolbarContent {
    /// 标题/状态类条目仅在水平导航栏展示，避免挤占窄垂直栏。
    @ToolbarContentBuilder
    func duoHorizontalOnlyAxis() -> some ToolbarContent {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                axisBehavior(.horizontalOnly)
            } else {
                self
            }
        #else
            self
        #endif
    }

    /// 高频动作按钮优先进入 iOS 27.1+ 系统垂直栏，方便折叠态单手触达。
    @ToolbarContentBuilder
    func duoVerticalPreferredAxis() -> some ToolbarContent {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                axisBehavior(.verticalPreferred)
            } else {
                self
            }
        #else
            self
        #endif
    }
}
