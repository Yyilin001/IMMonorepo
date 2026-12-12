import SwiftUI
import IMClientKit
import IMCore

/// Content stays opaque; Liquid Glass belongs to floating controls and navigation.
/// Explicit semantic fonts and a scrollable layout keep empty conversations
/// readable at every supported content size, including accessibility sizes.
struct ConversationEmptyState: View {
    let title: String
    let symbol: String
    let description: String

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                label
                .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height - 48))
                .padding(24)
            }
        }
    }

    var label: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.largeTitle).foregroundStyle(VisualStyle.accent)
                .frame(width: 88, height: 88)
                .background(VisualStyle.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 28))
                .accessibilityHidden(true)
            Text(title).font(.title2.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("im.conversation.empty.title")
            Text(description).font(.body).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("im.conversation.empty.description")
        }
        .multilineTextAlignment(.center)
    }
}

struct UnreadBadge: View {
    let count: UInt64
    @ScaledMetric(relativeTo: .caption2) private var diameter: CGFloat = 22

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .minimumScaleFactor(0.75)
            .lineLimit(1)
            .frame(width: diameter, height: diameter)
            .background(VisualStyle.unreadBadge, in: Capsule())
            .accessibilityLabel("\(count) 条未读")
    }
}

struct ConversationSummaryRow: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.item == rhs.item && lhs.secondaryText == rhs.secondaryText }
    let item: ConversationListItem
    var secondaryText: Color = .secondary
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 52

    var body: some View {
        if case .profile(let key) = ConversationLabel(item: item) {
            ProfilePresentationView(key: key, size: avatarSize) { profile in
                row(title: profile.name ?? "会话") { ProfileAvatar(user: profile, size: avatarSize) }
            }
        } else if item.kind == .group, let room = try? RoomID(item.id) {
            row(title: item.title) {
                AuthorizedGroupAvatarView(roomID: room, size: avatarSize, fallbackTitle: item.title)
            }
        } else {
            row(title: "会话") { AvatarPlaceholder(size: avatarSize) }
        }
    }

    private func row(title: String, @ViewBuilder avatar: () -> some View) -> some View {
        HStack(spacing: 14) {
            avatar()
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title).font(.body.weight(.semibold)).lineLimit(1)
                    if let kind = item.kind.directAccountKind, let badge = kind.badgeTitle {
                        Text(badge).font(.caption2).foregroundStyle(secondaryText)
                            .accessibilityIdentifier("im.conversation.account-kind.\(kind.rawValue)")
                    }
                    if item.isPinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(secondaryText).accessibilityHidden(true)
                    }
                    Spacer(minLength: 4)
                    Text(item.lastActivity, format: .dateTime.hour().minute())
                        .font(.caption).foregroundStyle(secondaryText)
                }
                HStack(spacing: 10) {
                    Text((item.isOutgoing ? "我：" : "") + item.preview)
                        .font(.subheadline).foregroundStyle(secondaryText)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if item.muteUntil.map({ $0 > .now }) == true {
                        Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(secondaryText).accessibilityLabel("免打扰")
                    }
                    if let count = item.unreadCount, count > 0 {
                        UnreadBadge(count: count)
                            .accessibilityIdentifier("im.conversation.unread.\(item.id)")
                    }
                }
            }
        }
        .padding(.vertical, 12)
    }
}

struct SettingsLabel: View {
    let title: String
    let symbol: String
    var tint: Color = VisualStyle.accent
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .symbolRenderingMode(.monochrome)
                .font(.body.weight(.medium))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(colorScheme == .dark ? 0.18 : 0.10),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(Color.primary)
                .lineLimit(1)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
        }
    }
}

/// The same personal-page layout is used by authenticated sessions and mock browsing.
struct AccountHomeView: View {
    var displayName: String = "我的资料"
    var handle: String = ""
    var avatarKey: ProfileViewLookupKey? = nil
    var avatar: AvatarReference? = nil
    var selectedRoute: AccountRoute? = nil
    let canOpenPublicIdentity: Bool
    let canOpenDevices: Bool
    let canOpenSecurity: Bool
    let openPublicIdentity: () -> Void
    let openDevices: () -> Void
    let openPrivacy: () -> Void
    let openSecurity: () -> Void
    let openFavorites: () -> Void
    let openResources: () -> Void
    let openSettings: () -> Void

    // 分栏侧栏的默认行底色与单栏不同，选中态只在统一的分组底色上叠加高亮。
    private func rowBackground(for route: AccountRoute) -> some View {
        VisualStyle.surface.overlay {
            if selectedRoute == route { VisualStyle.accent.opacity(0.14) }
        }
    }

    private var profileHeader: some View {
        HStack(spacing: 16) {
            if let avatarKey {
                AuthorizedAvatarView(key: avatarKey, size: 64)
                    .id(avatar?.mediaID)
            } else {
                AvatarPlaceholder(title: displayName, size: 64)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(displayName.isEmpty ? "我的资料" : displayName)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !handle.isEmpty {
                    Text(handle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(canOpenPublicIdentity ? "编辑个人资料" : "个人空间")
                    .font(.caption)
                    .foregroundStyle(VisualStyle.accent)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if canOpenPublicIdentity {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }.padding(.vertical, 12)
    }

    var body: some View {
        Group {
            PlatformGroupedList {
                Section {
                    if canOpenPublicIdentity {
                        Button(action: openPublicIdentity) { profileHeader }
                            .buttonStyle(PlatformListRowButtonStyle())
                            .accessibilityIdentifier("im.identity.open")
                    } else {
                        profileHeader
                    }
                }
                .listRowBackground(VisualStyle.surface)
                Section("内容与管理") {
                    Button(action: openFavorites) {
                        SettingsLabel(title: "收藏", symbol: "star", tint: VisualStyle.AccountIcon.favorites)
                    }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .listRowBackground(rowBackground(for: .favorites))
                    .accessibilityIdentifier("im.message.favorites")
                    Button(action: openResources) {
                        SettingsLabel(title: "文件与存储", symbol: "folder", tint: .blue)
                    }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .listRowBackground(rowBackground(for: .resources))
                    .accessibilityIdentifier("im.resources.open")
                }
                Section("账号与隐私") {
                    Button(action: openPrivacy) {
                        SettingsLabel(title: "消息与隐私", symbol: "hand.raised", tint: VisualStyle.AccountIcon.privacy)
                    }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .listRowBackground(rowBackground(for: .privacy))
                    .accessibilityIdentifier("im.privacy.open")
                    if canOpenDevices {
                        Button(action: openDevices) {
                            SettingsLabel(title: "登录设备", symbol: "iphone", tint: VisualStyle.AccountIcon.devices)
                        }
                        .buttonStyle(PlatformListRowButtonStyle())
                        .listRowBackground(rowBackground(for: .deviceSessions))
                        .accessibilityIdentifier("im.device-sessions.open")
                    }
                    if canOpenSecurity {
                        Button(action: openSecurity) {
                            SettingsLabel(title: "账号安全", symbol: "lock", tint: VisualStyle.AccountIcon.security)
                        }
                        .buttonStyle(PlatformListRowButtonStyle())
                        .listRowBackground(rowBackground(for: .accountSecurity))
                        .accessibilityIdentifier("im.security.open")
                    }
                }
                Section {
                    Button(action: openSettings) {
                        SettingsLabel(title: "设置", symbol: "gearshape", tint: VisualStyle.AccountIcon.settings)
                    }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .listRowBackground(rowBackground(for: .settings))
                    .accessibilityIdentifier("im.settings.open")
                }
            }
            #if os(iOS)
            .listRowSpacing(0)
            .listSectionSpacing(22)
            #endif
            .groupedPageSurface()
            .navigationTitle("我的")
            .platformInlineNavigationTitle()
            .accessibilityIdentifier("im.account.home")
        }
    }
}
