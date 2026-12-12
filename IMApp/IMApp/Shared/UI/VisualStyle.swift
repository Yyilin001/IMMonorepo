import SwiftUI

/// Shared presentation tokens. These carry no account or messaging state.
enum VisualStyle {
    static let accent = Color.primary
    static let canvas = PlatformSystemColors.systemBackground
    static let surface = PlatformSystemColors.secondarySystemGroupedBackground
    // A dark neutral fill keeps white button labels readable in either appearance.
    static let outgoing = Color(white: 0.24)
    static let unreadBadge = Color(red: 0.79, green: 0.13, blue: 0.18)
    static let incoming = PlatformSystemColors.secondarySystemBackground
    static let separator = Color.primary.opacity(0.08)
    static let avatarTint = Color.secondary

    enum AccountIcon {
        static let favorites = adaptiveTint(light: 0xA86B18, dark: 0xE8B566)
        static let privacy = adaptiveTint(light: 0x237D76, dark: 0x77C9BE)
        static let devices = adaptiveTint(light: 0x57718F, dark: 0xA1B8D4)
        static let security = adaptiveTint(light: 0x328252, dark: 0x83C99A)
        static let settings = adaptiveTint(light: 0x5A6370, dark: 0xA4AEB9)

        private static func adaptiveTint(light: UInt32, dark: UInt32) -> Color {
            PlatformSystemColors.adaptiveRGB(light: light, dark: dark)
        }
    }

}

struct AvatarPlaceholder: View {
    var symbol = "person.fill"
    var title: String? = nil
    var size: CGFloat = 52

    var body: some View {
        let color = VisualStyle.avatarTint
        RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
            .fill(color.opacity(0.13).gradient)
            .overlay {
                if let title, let first = title.first {
                    Text(String(first)).font(.system(size: size * 0.36, weight: .semibold, design: .rounded))
                        .foregroundStyle(color)
                } else {
                    Image(systemName: symbol).font(.system(size: size * 0.36, weight: .medium))
                        .foregroundStyle(color)
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        let minHeight: CGFloat = 50
        let cornerRadius: CGFloat = 16
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background(
                isEnabled
                    ? VisualStyle.outgoing.opacity(isHovering ? 0.90 : 1.0)
                    : Color.secondary.opacity(0.35),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .onHover { isHovering = $0 }
    }
}

/// 跨平台列表/表单整行按钮样式：消除 macOS 默认的灰色立体 Push Button 边框，
/// 保持与 iOS 及 macOS 系统设置一致的齐边行布局与柔和反馈。
struct PlatformListRowButtonStyle: ButtonStyle {
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            #if os(macOS)
            .opacity(configuration.isPressed ? 0.68 : (isHovering ? 0.84 : 1.0))
            .onHover { isHovering = $0 }
            #else
            .opacity(configuration.isPressed ? 0.72 : 1)
            #endif
    }
}

/// 列表/表单内危险操作整行按钮（如退出登录、退出设备）：与 iOS 一致的无边框红色整行样式。
struct PlatformDestructiveRowButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? Color.red : Color.secondary)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            #if os(macOS)
            .opacity(configuration.isPressed ? 0.68 : (isHovering && isEnabled ? 0.82 : 1.0))
            .onHover { isHovering = $0 }
            #else
            .opacity(configuration.isPressed ? 0.72 : 1)
            #endif
    }
}

/// 桌面端友好图标按钮样式：无系统方框边框，悬停时呈现轻柔圆形高亮。
struct PlatformIconButtonStyle: ButtonStyle {
    var size: CGFloat = 34
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .background(
                Circle()
                    .fill(
                        configuration.isPressed
                            ? Color.primary.opacity(0.14)
                            : (isHovering && isEnabled ? Color.primary.opacity(0.08) : Color.clear)
                    )
            )
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { isHovering = $0 }
    }
}

private struct PageSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.scrollContentBackground(.hidden)
            .background(VisualStyle.canvas)
            .tint(VisualStyle.accent)
    }
}

/// Native grouped containers keep cards distinct from their surrounding canvas.
private struct GroupedPageSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .platformGroupedListStyle()
            .platformGroupedFormStyle()
            .scrollContentBackground(.hidden)
            .background(PlatformSystemColors.systemGroupedBackground)
            .tint(VisualStyle.accent)
    }
}

private struct InputSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .textFieldStyle(.plain)
            #endif
            .padding(14)
            .frame(minHeight: 50)
            .background(VisualStyle.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(VisualStyle.separator)
            }
    }
}

extension View {
    func pageSurface() -> some View { modifier(PageSurface()) }
    func groupedPageSurface() -> some View { modifier(GroupedPageSurface()) }
    func inputSurface() -> some View { modifier(InputSurface()) }
}
