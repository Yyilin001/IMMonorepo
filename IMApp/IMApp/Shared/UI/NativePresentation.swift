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
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.secondaryText == rhs.secondaryText
            && lhs.display?.id == rhs.display?.id
            && lhs.avatarImage?.image === rhs.avatarImage?.image
    }
    let item: ConversationListItem
    var display: ProfileDisplay?
    var avatarImage: SendableImage?
    var secondaryText: Color = .secondary
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 52

    var body: some View {
        HStack(spacing: 14) {
            if let avatarImage {
                Image(uiImage: avatarImage.image).resizable().scaledToFill()
                    .frame(width: avatarSize, height: avatarSize)
                    .clipShape(RoundedRectangle(cornerRadius: avatarSize * 0.32))
                    .accessibilityHidden(true)
            } else if item.kind == .group {
                AvatarPlaceholder(symbol: "person.2.fill", title: item.title, size: avatarSize)
            } else {
                AvatarPlaceholder(title: display?.name ?? item.title, size: avatarSize)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(display?.name ?? item.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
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
        HStack {
            Label {
                Text(title).foregroundStyle(Color.primary)
            } icon: {
                Image(systemName: symbol)
                    .symbolRenderingMode(.monochrome)
                    .font(.body.weight(.medium))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(colorScheme == .dark ? 0.18 : 0.10),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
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
    var avatarResource: ResourceKey? = nil
    let canOpenPublicIdentity: Bool
    let canOpenDevices: Bool
    let canOpenSecurity: Bool
    let openPublicIdentity: () -> Void
    let openDevices: () -> Void
    let openPrivacy: () -> Void
    let openSecurity: () -> Void
    let openFavorites: () -> Void
    let signOut: () -> Void
    @Environment(\.avatarImageStore) private var avatarImageStore
    @State private var avatarImage: SendableImage?

    private var profileHeader: some View {
        HStack(spacing: 16) {
            if let avatarImage {
                Image(uiImage: avatarImage.image).resizable().scaledToFill()
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 20.48))
                    .accessibilityHidden(true)
            } else if let avatarKey {
                AuthorizedAvatarView(key: avatarKey, size: 64)
                    .id(avatar?.mediaID)
            } else {
                AvatarPlaceholder(title: displayName, size: 64)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(displayName.isEmpty ? "我的资料" : displayName)
                    .font(.title3.weight(.semibold)).foregroundStyle(.primary)
                if !handle.isEmpty { Text(handle).font(.subheadline).foregroundStyle(.secondary) }
                Text(canOpenPublicIdentity ? "编辑个人资料" : "个人空间")
                    .font(.caption).foregroundStyle(VisualStyle.accent)
            }
            Spacer(minLength: 4)
            if canOpenPublicIdentity {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .padding(.vertical, 12)
        .task(id: avatarResource) {
            guard let avatarResource, let avatarImageStore else { avatarImage = nil; return }
            let request = AvatarResourceRequest(key: avatarResource, roomID: nil)
            guard let image = await avatarImageStore.image(for: request, pixels: 192) else { return }
            guard !Task.isCancelled else { return }
            avatarImage = image
        }
    }

    var body: some View {
        Group {
            List {
                Section {
                    if canOpenPublicIdentity {
                        Button(action: openPublicIdentity) { profileHeader }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("im.identity.open")
                    } else {
                        profileHeader
                    }
                }
                Section("内容与管理") {
                    Button(action: openFavorites) {
                        SettingsLabel(title: "收藏", symbol: "star", tint: VisualStyle.AccountIcon.favorites)
                    }
                        .accessibilityIdentifier("im.message.favorites")
                }
                Section("设置") {
                    Button(action: openPrivacy) {
                        SettingsLabel(title: "消息与隐私", symbol: "hand.raised", tint: VisualStyle.AccountIcon.privacy)
                    }
                        .accessibilityIdentifier("im.privacy.open")
                    if canOpenDevices {
                        Button(action: openDevices) {
                            SettingsLabel(title: "登录设备", symbol: "iphone", tint: VisualStyle.AccountIcon.devices)
                        }
                            .accessibilityIdentifier("im.device-sessions.open")
                    }
                    if canOpenSecurity {
                        Button(action: openSecurity) {
                            SettingsLabel(title: "账号安全", symbol: "lock", tint: VisualStyle.AccountIcon.security)
                        }
                            .accessibilityIdentifier("im.security.open")
                    }
                }
                Section {
                    Button(role: .destructive, action: signOut) {
                        Text("退出登录").frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .accessibilityIdentifier("im.sign-out")
                }
            }
            .listStyle(.insetGrouped)
            .listRowSpacing(0)
            .listSectionSpacing(22)
            .groupedPageSurface()
            .navigationTitle("我的")
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("im.account.home")
        }
    }
}
