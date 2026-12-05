import SwiftUI
import UIKit

/// Shared presentation tokens. These carry no account or messaging state.
enum VisualStyle {
    static let accent = Color.primary
    static let canvas = Color(uiColor: .systemBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    // A dark neutral fill keeps white button labels readable in either appearance.
    static let outgoing = Color(white: 0.24)
    static let unreadBadge = Color(red: 0.79, green: 0.13, blue: 0.18)
    static let incoming = Color(uiColor: .secondarySystemBackground)
    static let separator = Color.primary.opacity(0.08)
    static let avatarTint = Color.secondary

    enum AccountIcon {
        static let favorites = adaptiveTint(light: 0xA86B18, dark: 0xE8B566)
        static let privacy = adaptiveTint(light: 0x237D76, dark: 0x77C9BE)
        static let devices = adaptiveTint(light: 0x57718F, dark: 0xA1B8D4)
        static let security = adaptiveTint(light: 0x328252, dark: 0x83C99A)

        private static func adaptiveTint(light: UInt32, dark: UInt32) -> Color {
            Color(uiColor: UIColor { traits in
                let rgb = traits.userInterfaceStyle == .dark ? dark : light
                return UIColor(
                    red: CGFloat((rgb >> 16) & 0xFF) / 255,
                    green: CGFloat((rgb >> 8) & 0xFF) / 255,
                    blue: CGFloat(rgb & 0xFF) / 255,
                    alpha: 1
                )
            })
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
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(isEnabled ? VisualStyle.outgoing : Color.secondary.opacity(0.35),
                        in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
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
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .tint(VisualStyle.accent)
    }
}

private struct InputSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(16).frame(minHeight: 54)
            .background(VisualStyle.surface, in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(VisualStyle.separator) }
    }
}

extension View {
    func pageSurface() -> some View { modifier(PageSurface()) }
    func groupedPageSurface() -> some View { modifier(GroupedPageSurface()) }
    func inputSurface() -> some View { modifier(InputSurface()) }
}
