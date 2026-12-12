import IMClientKit
import IMCore
import SwiftUI

/// 分栏模式下的左上角自定义垂直导航栏：
/// 固定窄宽，顶部纵向排列头像与主模块入口（消息 / 联系人 / 我的），
/// 右侧承接两栏 `NavigationSplitView`（列表栏 + 详情栏）。
struct SplitNavigationRail: View {
    let selectedTab: RootNavigationStore.Tab
    let unreadConversationCount: Int
    let incomingFriendRequestCount: Int
    let avatarKey: ProfileViewLookupKey?
    let avatar: AvatarReference?
    let displayName: String
    let canOpenPublicIdentity: Bool
    let onSelectTab: (RootNavigationStore.Tab) -> Void
    let onOpenPublicIdentity: () -> Void

    @State private var hoveredTab: RootNavigationStore.Tab?
    @State private var isHoveringAvatar = false

    var body: some View {
        VStack(spacing: 8) {
            railItem(
                tab: .conversations,
                title: "消息",
                symbol: "message",
                selectedSymbol: "message.fill",
                badgeCount: unreadConversationCount,
                shortcut: "1",
                identifier: "im.rail.conversations"
            )

            railItem(
                tab: .contacts,
                title: "联系人",
                symbol: "person.2",
                selectedSymbol: "person.2.fill",
                badgeCount: incomingFriendRequestCount,
                shortcut: "2",
                identifier: "im.rail.contacts"
            )

            railItem(
                tab: .account,
                title: "我的",
                symbol: "person.crop.circle",
                selectedSymbol: "person.crop.circle.fill",
                badgeCount: 0,
                shortcut: "3",
                identifier: "im.rail.account"
            )

            Spacer(minLength: 0)
        }
        .padding(.top, 10)
        .padding(.horizontal, 7)
        .frame(width: 68)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(PlatformSystemColors.secondarySystemBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("主导航栏")
    }

    @ViewBuilder
    private var profileAvatar: some View {
        let avatarView = Group {
            if let avatarKey {
                AuthorizedAvatarView(key: avatarKey, size: 34)
                    .id(avatar?.mediaID)
            } else {
                AvatarPlaceholder(title: displayName, size: 34)
            }
        }
        if canOpenPublicIdentity {
            Button(action: onOpenPublicIdentity) {
                avatarView
                    .frame(width: 42, height: 42)
                    .background(
                        Circle().fill(isHoveringAvatar ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringAvatar = $0 }
            .help("编辑个人资料")
            .accessibilityLabel("编辑个人资料")
            .accessibilityIdentifier("im.rail.profile")
        } else {
            avatarView
                .frame(width: 42, height: 42)
        }
    }

    private func railItem(
        tab: RootNavigationStore.Tab,
        title: String,
        symbol: String,
        selectedSymbol: String,
        badgeCount: Int,
        shortcut: KeyEquivalent,
        identifier: String
    ) -> some View {
        let isSelected = selectedTab == tab
        let isHovered = hoveredTab == tab
        return Button {
            onSelectTab(tab)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: isSelected ? selectedSymbol : symbol)
                    .font(.system(size: 19, weight: isSelected ? .semibold : .regular))
                    .frame(height: 22)
                    .overlay(alignment: .topTrailing) {
                        if badgeCount > 0 {
                            UnreadBadge(count: UInt64(badgeCount))
                                .fixedSize()
                                .offset(x: 12, y: -6)
                        }
                    }
                Text(title)
                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? VisualStyle.accent : .secondary)
            .frame(width: 54, height: 50)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        isSelected
                            ? VisualStyle.accent.opacity(0.14)
                            : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut, modifiers: .command)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(badgeCount > 0 ? "\(badgeCount) 条未读" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
        .onHover { hovering in
            if hovering {
                hoveredTab = tab
            } else if hoveredTab == tab {
                hoveredTab = nil
            }
        }
    }
}

struct SplitDetailPlaceholderView: View {
    let tab: RootNavigationStore.Tab

    var body: some View {
        Group {
            switch tab {
            case .conversations:
                ContentUnavailableView(
                    "选择一个会话",
                    systemImage: "message",
                    description: Text("从左侧列表选择聊天，或新建一段对话。")
                )
            case .contacts:
                ContentUnavailableView(
                    "选择一个联系人",
                    systemImage: "person.2",
                    description: Text("从左侧查看好友资料、群组或好友申请。")
                )
            case .account:
                ContentUnavailableView(
                    "个人与设置",
                    systemImage: "person.crop.circle",
                    description: Text("从左侧选择要查看的设置项。")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pageSurface()
    }
}
