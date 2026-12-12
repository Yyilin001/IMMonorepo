import IMClientKit
import IMCore
import SwiftUI

/// A destination in the chat's existing navigation stack. Settings owns the
/// sheets it opens; returning from those sheets keeps the settings page visible.
struct ConversationSettingsView: View {
    let store: ConversationDetailStore
    var groupInvitationStore: GroupInvitationStore? = nil
    @Environment(\.userInteractionContext) private var context
    @Environment(\.accountResourceLibrary) private var resourceLibrary
    @State private var avatarPageID = UUID()
    @State private var presentedSheet: PresentedSheet?
    @State private var isUpdating = false
    @State private var lastItem: ConversationListItem?

    private enum PresentedSheet: Identifiable {
        case members, announcement, permissions, invitations
        case avatar(GroupAvatarManagementStore)
        case nickname(NameEditorStore)
        var id: String {
            switch self {
            case .members: "members"
            case .announcement: "announcement"
            case .permissions: "permissions"
            case .invitations: "invitations"
            case .avatar: "avatar"
            case .nickname: "nickname"
            }
        }
    }

    private var item: ConversationListItem? {
        lastItem ?? context?.conversations.items.first { $0.id == store.roomID }
    }

    var body: some View {
        @Bindable var group = store.groupManagement
        Form {
            identitySection
            if store.canSearchMessages || resourceLibrary != nil {
                Section("聊天内容") {
                    if let resourceLibrary, let room = try? RoomID(store.roomID) {
                        NavigationLink {
                            AccountResourceDirectory(library: resourceLibrary, room: room)
                        } label: {
                            rowLabel("聊天文件", symbol: "folder", color: .blue)
                        }
                        .accessibilityIdentifier("im.chat-settings.files")
                    }
                    if store.canSearchMessages, let navigation = context?.navigation {
                        Button {
                            navigation.push(ConversationDetailDestination.chatSearch(roomID: store.roomID))
                        } label: {
                            HStack {
                                rowLabel("搜索聊天记录", symbol: "magnifyingglass", color: .indigo)
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlatformListRowButtonStyle())
                        .accessibilityIdentifier("im.message.search.current-room")
                    } else if store.canSearchMessages {
                        NavigationLink(value: ConversationDetailDestination.chatSearch(roomID: store.roomID)) {
                            rowLabel("搜索聊天记录", symbol: "magnifyingglass", color: .indigo)
                        }
                        .accessibilityIdentifier("im.message.search.current-room")
                    }
                }
            }
            if let item {
                Section("会话整理") {
                    Toggle(isOn: Binding(get: { item.isPinned }, set: { update(isPinned: $0) })) {
                        rowLabel("置顶聊天", symbol: "pin", color: .orange)
                    }.accessibilityIdentifier("im.chat-settings.pin")
                    Toggle(isOn: Binding(get: { item.isArchived }, set: { update(isArchived: $0) })) {
                        rowLabel("隐藏聊天", symbol: "eye.slash", color: .blue)
                    }.accessibilityIdentifier("im.chat-settings.archive")
                }.disabled(isUpdating)
                Section("消息通知") {
                    Menu {
                        Button("1 小时") { mute(seconds: 3600) }
                        Button("8 小时") { mute(seconds: 28800) }
                        Button("1 天") { mute(seconds: 86400) }
                        Button("持续免打扰") { mute(seconds: 315_576_000) }
                        if item.muteUntil.map({ $0 > Date() }) == true {
                            Button("取消免打扰") { update(muteUntil: .some(nil)) }
                        }
                    } label: {
                        HStack {
                            rowLabel("消息免打扰", symbol: "bell.slash", color: .purple)
                            Spacer()
                            Text(item.muteUntil.map({ $0 > Date() }) == true ? "已开启" : "未开启")
                                .foregroundStyle(.secondary)
                        }
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    #endif
                    .accessibilityIdentifier("im.chat-settings.mute")
                }.disabled(isUpdating)
            }
            if store.isGroupConversation { groupSections }
            ConversationPendingActions(store: store)
            if let feedback = context?.conversations.conversationStateFeedback {
                Section { Text(feedback).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .groupedPageSurface()
        #if os(iOS)
        .listRowSpacing(0)
        #endif
        .navigationTitle(store.isGroupConversation ? "群聊设置" : "会话设置")
        .platformInlineNavigationTitle()
        .accessibilityIdentifier("im.chat-settings")
        .task { await store.observeReadSync() }
        .task { await store.observeMessageMutations() }
        .task { await store.observeForwardPlans() }
        .task { if store.isGroupConversation { await group.observeGroupCapabilities() } }
        .task { if store.isGroupConversation { await group.observeMembership() } }
        .task { if store.isGroupConversation { await group.observeMemberAdministration() } }
        .task { await group.observeMessageRemoval() }
        .sheet(item: $group.groupCapabilityReconfirmation) { proposal in
            GroupActionConfirmation(store: group, proposal: proposal)
                .platformSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 460, idealHeight: 560)
        }
        .sheet(item: $presentedSheet) { sheet in
            Group {
                switch sheet {
                case .members: GroupMembersSheet(store: store.groupManagement)
                case .announcement: GroupAnnouncementSheet(store: store.groupManagement)
                case .permissions: GroupPermissionsSheet(store: store.groupManagement)
                case .avatar(let manager): GroupAvatarManagementView(store: manager)
                case .nickname(let editor): NameEditorView(store: editor)
                case .invitations:
                    if let groupInvitationStore {
                        GroupInvitationManagementSheet(store: groupInvitationStore, roomID: store.roomID)
                    }
                }
            }
            .platformSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 460, idealHeight: 560)
        }
        // Include sheet presentation in the same live avatar authority scope.
        .authorPresentationPage(context: .list(avatarPageID))
        .task(id: context?.conversations.items) {
            guard let context,
                  let source = context.conversations.items.first(where: { $0.id == store.roomID }) ?? lastItem else { return }
            lastItem = await context.conversations.displayedConversationState(source)
        }
    }

    @ViewBuilder private var identitySection: some View {
        if let peerKey = store.presentationKey {
            Section {
                Button { context?.navigation.push(ConversationDetailDestination.profile(peerKey)) } label: {
                    ProfilePresentationView(key: peerKey, size: 52) { profile in
                        HStack(spacing: 12) {
                            ProfileAvatar(user: profile, size: 52)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(profile.name ?? "用户").font(.headline).lineLimit(1)
                                Text("查看用户资料").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                        }.foregroundStyle(.primary).padding(.vertical, 6)
                    }
                }
                .buttonStyle(PlatformListRowButtonStyle())
                .accessibilityIdentifier("im.chat-settings.profile")
            }
        } else if store.isGroupConversation, let room = try? RoomID(store.roomID) {
            Section {
                if store.hasGroupAvatarManagement {
                    Button {
                        if let manager = store.groupAvatarManagementStore() { presentedSheet = .avatar(manager) }
                    } label: { groupIdentity(room: room) }
                    .buttonStyle(GroupAvatarRowButtonStyle())
                    .accessibilityLabel("群头像，\(store.title)")
                    .accessibilityHint("查看或更改群头像")
                    .accessibilityIdentifier("im.group.avatar.manage")
                } else {
                    groupIdentity(room: room)
                }
            }
        }
    }

    private func groupIdentity(room: RoomID) -> some View {
        HStack(spacing: 12) {
            AuthorizedGroupAvatarView(roomID: room, size: 52, fallbackTitle: store.title)
            Text(store.title).font(.headline).lineLimit(2)
            Spacer()
            if store.hasGroupAvatarManagement {
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.primary)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var groupSections: some View {
        Section("群聊信息") {
            action("群成员", symbol: "person.2", color: .blue, identifier: "im.group.members") { presentedSheet = .members }
            action("群公告", symbol: "megaphone", color: .orange, identifier: "im.group.announcement") { presentedSheet = .announcement }
        }
        if store.canEditOwnGroupNickname {
            Section("我在本群") {
                action("我的群昵称", symbol: "pencil", color: .teal, identifier: "im.group.nickname.edit") {
                    if let editor = store.ownGroupNicknameEditor() { presentedSheet = .nickname(editor) }
                }
            }
        }
        Section("群管理") {
            action("群权限", symbol: "lock.shield", color: .indigo, identifier: "im.group.permissions") { presentedSheet = .permissions }
            if groupInvitationStore != nil {
                action("邀请成员", symbol: "person.badge.plus", color: .green, identifier: "im.group.invitations") { presentedSheet = .invitations }
            }
        }
    }

    private func rowLabel(_ title: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.body.weight(.medium)).foregroundStyle(color)
                .frame(width: 30, height: 30)
                .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            Text(title).foregroundStyle(.primary).lineLimit(1)
        }
    }
    private func action(_ title: String, symbol: String, color: Color, identifier: String,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack {
                rowLabel(title, symbol: symbol, color: color)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(PlatformListRowButtonStyle())
        .accessibilityIdentifier(identifier)
    }
    private func mute(seconds: TimeInterval) { update(muteUntil: .some(Date().addingTimeInterval(seconds))) }
    private func update(isPinned: Bool? = nil, isArchived: Bool? = nil, muteUntil: Date?? = nil) {
        guard !isUpdating, let context, let item else { return }
        isUpdating = true
        Task {
            defer { isUpdating = false }
            await context.conversations.updateConversationState(item, isPinned: isPinned, isArchived: isArchived, muteUntil: muteUntil)
            await context.conversations.refresh()
            lastItem = await context.conversations.displayedConversationState(context.conversations.items.first { $0.id == store.roomID } ?? item)
        }
    }
}

private struct GroupAvatarRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? Color.primary.opacity(0.04) : Color.clear)
    }
}
