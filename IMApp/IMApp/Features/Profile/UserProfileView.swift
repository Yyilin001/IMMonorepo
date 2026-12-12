import IMClientKit
import IMCore
import Observation
import SwiftUI

/// Shared navigation and actions; profile pixels still use the caller's authorized context.
struct UserInteractionContext: Equatable {
    let contacts: ContactsStore
    let conversations: ConversationListStore
    let navigation: RootNavigationStore

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.contacts === rhs.contacts
            && lhs.conversations === rhs.conversations
            && lhs.navigation === rhs.navigation
    }
}
private struct UserInteractionContextKey: EnvironmentKey {
    static let defaultValue: UserInteractionContext? = nil
}
extension EnvironmentValues {
    var userInteractionContext: UserInteractionContext? {
        get { self[UserInteractionContextKey.self] }
        set { self[UserInteractionContextKey.self] = newValue }
    }
}

@MainActor @Observable
final class UserProfileActionStore {
    enum Relationship: Equatable { case stranger, friend, incoming, outgoing, blocked }
    let target: UserID
    private let manager: any SocialOperationManaging
    private let notifier: ProjectionChangeNotifier?
    private(set) var snapshot: SocialOperationSnapshot?
    private(set) var isUpdating = false
    private(set) var pending = false
    private(set) var retryWorkID: UUID?
    private(set) var feedback: String?
    private var refreshGeneration = 0

    init(target: UserID, manager: any SocialOperationManaging, notifier: ProjectionChangeNotifier?) {
        self.target = target; self.manager = manager; self.notifier = notifier
    }
    var relationship: Relationship? {
        guard let snapshot else { return nil }
        if snapshot.isBlocked { return .blocked }
        switch snapshot.relationshipState {
        case .accepted: return .friend
        case .pending: return snapshot.requestedByUserID == snapshot.actorUserID ? .outgoing : .incoming
        default: return .stranger
        }
    }
    var relationshipTitle: String {
        switch relationship {
        case .friend: "已是好友"
        case .incoming: "对方请求添加你为好友"
        case .outgoing: "好友申请已发送，等待对方接受"
        case .blocked: "你已屏蔽此用户"
        case .stranger: "对方还不是你的好友"
        case nil: "关系信息暂不可用"
        }
    }
    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        do {
            let value = try await manager.socialBaseline(target: target)
            try Task.checkCancellation()
            guard value.targetUserID == target else { throw SocialOperationValidationError.invalidSnapshot }
            guard generation == refreshGeneration else { return }
            snapshot = value
        } catch is CancellationError { }
        catch { if generation == refreshGeneration { snapshot = nil; feedback = "无法读取关系，请重试。" } }
    }
    func run() async {
        await refresh()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.observeOperations() }
            if let notifier {
                group.addTask {
                    await ProjectionRefreshObserver.run(await notifier.updates(scopes: .contacts)) {
                        await self.refresh()
                    }
                }
            }
            await group.waitForAll()
        }
    }
    private func observeOperations() async {
        do {
            var previous: [SocialOperationPending] = []
            for try await values in await manager.socialUpdates() {
                try Task.checkCancellation()
                let relevant = values.filter { $0.command.targetUserID == target }
                guard relevant != previous else { continue }
                previous = relevant
                pending = relevant.contains { $0.work.scheduling != .finished }
                retryWorkID = relevant.first { $0.work.scheduling == .needsAttention }?.work.id
                if let last = relevant.first, last.work.scheduling == .finished {
                    feedback = last.work.execution == .committed ? nil : "操作未完成，请刷新后重试。"
                    await refresh()
                }
            }
        } catch is CancellationError { }
        catch { feedback = "暂时无法更新操作状态。" }
    }
    func retry() async {
        guard let id = retryWorkID, !isUpdating else { return }
        isUpdating = true
        defer { isUpdating = false }
        do { try await manager.resumeSocialConfirmation(workID: id) }
        catch { feedback = "无法重试，请稍后再试。" }
    }
    func submit(_ action: SocialOperationAction) async {
        guard !isUpdating, !pending, let snapshot else { return }
        // The visible baseline belongs to this click. Never silently replace its revision.
        let allowed: Bool = switch action {
        case .relationship(.request): relationship == .stranger
        case .relationship(.accept), .relationship(.reject): relationship == .incoming
        case .relationship(.remove): relationship == .friend || relationship == .outgoing
        case .userBlock(.block): relationship != .blocked
        case .userBlock(.unblock): relationship == .blocked
        }
        guard allowed else { return }
        isUpdating = true
        defer { isUpdating = false }
        pending = true
        feedback = "正在处理…"
        do {
            try await manager.enqueueSocial(action: action, snapshot: snapshot)
        } catch is CancellationError { pending = false }
        catch { pending = false; feedback = "无法提交，请刷新关系后重试。" }
    }
}

struct UserProfileSheet: View {
    let key: ProfileViewLookupKey
    let usesNavigationStack: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.userInteractionContext) private var context
    @Environment(\.colorScheme) private var colorScheme
    @State private var identity: PublicIdentity?
    @State private var actions: UserProfileActionStore?
    @State private var confirmation: SocialOperationAction?
    @State private var nameEditor: NameEditorStore?
    @State private var previewAvatar: PlatformImage?
    @State private var copiedHandle = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var pageID = UUID()
    @State private var messageTask: Task<Void, Never>?
    @State private var messageFeedback: String?
    @State private var localNavigation = RootNavigationStore()
    private let injectedNavigation: RootNavigationStore?
    init(key: ProfileViewLookupKey, usesNavigationStack: Bool = true,
         navigation: RootNavigationStore? = nil) {
        self.key = key
        self.usesNavigationStack = usesNavigationStack
        injectedNavigation = navigation
    }

    private var profileNavigation: RootNavigationStore { injectedNavigation ?? localNavigation }

    var body: some View {
        Group {
            if usesNavigationStack {
                NavigationStack(path: profileNavigation.pathBinding) {
                    Group {
                        if let context {
                            profileContent
                                .conversationDestinations(.init(
                                    conversationStore: context.conversations,
                                    groupInvitationStore: nil))
                        } else {
                            profileContent
                        }
                    }
                }
                .environment(\.userInteractionContext, context.map {
                    .init(contacts: $0.contacts, conversations: $0.conversations, navigation: profileNavigation)
                })
            } else {
                profileContent
            }
        }
        .onDisappear {
            messageTask?.cancel()
            messageTask = nil
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var friendContactItem: ContactListItem? {
        guard let item = context?.contacts.item(userID: key.userID.rawValue),
              item.relationship == .friend else { return nil }
        return item
    }

    private var profileContent: some View {
        ScrollView {
            ProfilePresentationView(key: key, size: 96) { profile in
                VStack(spacing: 18) {
                    heroHeader(profile: profile)
                    primaryActionBar
                    if let messageFeedback {
                        Text(messageFeedback)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                            .accessibilityIdentifier("im.user.message.feedback")
                    }
                    detailsCard(profile: profile)
                    if let actions {
                        statusFeedbackCard(actions)
                        managementCard(actions)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 36)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
        }
        .background(PlatformSystemColors.systemGroupedBackground)
        .refreshable {
            await actions?.refresh()
        }
        .navigationTitle("用户资料")
        .platformInlineNavigationTitle()
        .toolbar {
            if usesNavigationStack {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .platformTopBarTrailing) {
                Menu {
                    if let handle = knownIdentity?.handle.description {
                        Button("复制公开 ID", systemImage: "doc.on.doc") {
                            copyHandle(handle)
                        }
                    }
                    Button("刷新资料", systemImage: "arrow.clockwise") {
                        Task { await actions?.refresh() }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("更多操作")
            }
        }
        .confirmationDialog(
            confirmation == .userBlock(.block) ? "屏蔽此人？" : "删除好友？",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible
        ) {
            Button(confirmation == .userBlock(.block) ? "屏蔽" : "删除好友", role: .destructive) {
                if let action = confirmation {
                    confirmation = nil
                    Task { await actions?.submit(action) }
                }
            }
        } message: {
            Text(confirmation == .userBlock(.block)
                ? "屏蔽后，你们将无法发送新的私聊消息，已有好友关系也会解除。解除屏蔽不会自动恢复好友。"
                : "删除好友后，你们将不再是好友。")
        }
        .sheet(item: Binding(get: { nameEditor.map { NameEditorPresentation(store: $0) } }, set: { if $0 == nil { nameEditor = nil } })) { value in
            NameEditorView(store: value.store)
                .platformSheetFrame(minWidth: 420, idealWidth: 460, minHeight: 280, idealHeight: 340)
        }
        .sheet(isPresented: Binding(get: { previewAvatar != nil }, set: { if !$0 { previewAvatar = nil } })) {
            if let previewAvatar {
                ProfileAvatarLightboxView(image: previewAvatar) {
                    self.previewAvatar = nil
                }
                .platformSheetFrame(minWidth: 520, idealWidth: 640, minHeight: 480, idealHeight: 560)
            }
        }
        .task(id: key) {
            actions = context?.contacts.profileActions(for: key.userID)
            await actions?.run()
        }
        .authorPresentationPage(context: .list(pageID))
        .accessibilityIdentifier("im.user.profile")
    }

    // MARK: - Hero Header

    private func heroHeader(profile: UserPresentation) -> some View {
        let primaryTitle = profile.name ?? knownIdentity?.displayName ?? "资料暂不可用"
        let publicNickname = profile.identity?.displayName ?? knownIdentity?.displayName
        let showDistinctNickname = publicNickname != nil && publicNickname != primaryTitle
        let handleText = profile.identity?.handle.description ?? knownIdentity?.handle.description

        return VStack(spacing: 14) {
            Group {
                if let avatarImage = profile.image?.image {
                    Button {
                        previewAvatar = avatarImage
                    } label: {
                        heroAvatar(profile: profile)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看高清头像")
                } else {
                    heroAvatar(profile: profile)
                }
            }

            VStack(spacing: 6) {
                Text(primaryTitle)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                if showDistinctNickname, let publicNickname {
                    Text("昵称：\(publicNickname)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let handleText {
                    Button {
                        copyHandle(handleText)
                    } label: {
                        HStack(spacing: 5) {
                            Text(handleText)
                                .accessibilityIdentifier("im.user.public-handle")
                            Image(systemName: copiedHandle ? "checkmark" : "doc.on.doc")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(copiedHandle ? Color.green : Color.secondary)
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("轻点复制公开 ID")
                } else {
                    Text("公开 ID 暂不可用")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("im.user.public-handle")
                }

                if let actions, let relationship = actions.relationship {
                    relationshipBadge(relationship: relationship, title: actions.relationshipTitle)
                        .padding(.top, 2)
                }
            }
            .onChange(of: profile.identity, initial: true) { _, value in
                identity = value
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    private func heroAvatar(profile: UserPresentation) -> some View {
        ProfileAvatar(user: profile, size: 96)
            .overlay {
                RoundedRectangle(cornerRadius: 96 * 0.32, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.07),
                        lineWidth: 1
                    )
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.10), radius: 14, y: 6)
    }

    private func relationshipBadge(relationship: UserProfileActionStore.Relationship, title: String) -> some View {
        let style: (symbol: String, tint: Color) = switch relationship {
        case .friend: ("checkmark.circle.fill", .green)
        case .incoming: ("person.badge.plus", .blue)
        case .outgoing: ("clock.fill", .orange)
        case .blocked: ("hand.raised.fill", .red)
        case .stranger: ("person.crop.circle", .secondary)
        }
        return HStack(spacing: 5) {
            Image(systemName: style.symbol)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(style.tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(relationship == .stranger ? Color.secondary : style.tint)
                .accessibilityIdentifier("im.user.relationship")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            style.tint.opacity(colorScheme == .dark ? 0.18 : 0.10),
            in: Capsule()
        )
    }

    // MARK: - Primary Actions

    @ViewBuilder
    private var primaryActionBar: some View {
        let canMessage = knownIdentity != nil && context != nil && actions?.relationship != .blocked
        let relationship = actions?.relationship
        let isBusy = actions?.isUpdating == true || actions?.pending == true

        if let actions, relationship == .blocked {
            Button {
                Task { await actions.submit(.userBlock(.unblock)) }
            } label: {
                Label("解除屏蔽", systemImage: "person.crop.circle.badge.checkmark")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(ProfileSecondaryActionStyle(tint: .blue))
            .disabled(isBusy)
            .accessibilityIdentifier("im.user.unblock")
        } else if let actions, relationship == .incoming {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        Task { await actions.submit(.relationship(.accept)) }
                    } label: {
                        Label("接受好友申请", systemImage: "checkmark")
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(isBusy)
                    .accessibilityIdentifier("im.user.accept")

                    Button(role: .destructive) {
                        Task { await actions.submit(.relationship(.reject)) }
                    } label: {
                        Label("拒绝申请", systemImage: "xmark")
                    }
                    .buttonStyle(ProfileSecondaryActionStyle(tint: .red))
                    .disabled(isBusy)
                }
                if canMessage {
                    messageActionButton(isProminent: false)
                }
            }
        } else if canMessage || relationship == .stranger || relationship == .outgoing {
            HStack(spacing: 10) {
                if canMessage {
                    messageActionButton(isProminent: true)
                }
                if let actions, relationship == .stranger {
                    Button {
                        Task { await actions.submit(.relationship(.request)) }
                    } label: {
                        Label("添加好友", systemImage: "person.badge.plus")
                    }
                    .buttonStyle(ProfileSecondaryActionStyle(tint: VisualStyle.accent))
                    .disabled(isBusy)
                    .accessibilityIdentifier("im.user.add-friend")
                } else if let actions, relationship == .outgoing {
                    Button {
                        Task { await actions.submit(.relationship(.remove)) }
                    } label: {
                        Label("撤销申请", systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(ProfileSecondaryActionStyle(tint: .orange))
                    .disabled(isBusy)
                    .accessibilityIdentifier("im.user.cancel-request")
                }
            }
        }
    }

    @ViewBuilder
    private func messageActionButton(isProminent: Bool) -> some View {
        let button = Button {
            openDirectConversation()
        } label: {
            HStack(spacing: 8) {
                if messageTask != nil {
                    ProgressView()
                        .controlSize(.small)
                        .tint(isProminent ? .white : VisualStyle.accent)
                } else {
                    Image(systemName: "bubble.left.fill")
                }
                Text("发消息")
            }
        }
        .disabled(knownIdentity == nil || context == nil || messageTask != nil)
        .accessibilityIdentifier("im.user.message")

        if isProminent {
            button.buttonStyle(PrimaryButtonStyle())
        } else {
            button.buttonStyle(ProfileSecondaryActionStyle(tint: VisualStyle.accent))
        }
    }

    private func openDirectConversation() {
        guard let context, let identity = knownIdentity, messageTask == nil else { return }
        messageFeedback = nil
        messageTask = Task {
            let destination = await context.conversations.openLocalFirstDirectConversation(with: identity)
            guard !Task.isCancelled else { return }
            messageTask = nil
            guard let destination else {
                messageFeedback = context.conversations.directConversationFeedback ?? "正在打开其他会话，请稍后重试。"
                return
            }
            if usesNavigationStack {
                // Keep the sheet and its profile state beneath the chat.
                profileNavigation.pushConversation(destination)
            } else {
                context.navigation.pushConversation(destination)
            }
        }
    }

    // MARK: - Details Card

    @ViewBuilder
    private func detailsCard(profile: UserPresentation) -> some View {
        let handle = profile.identity?.handle.description ?? knownIdentity?.handle.description
        let friendItem = friendContactItem
        let hasContent = handle != nil || friendItem != nil

        if hasContent {
            profileCard {
                VStack(spacing: 0) {
                    if let friendItem, let context {
                        Button {
                            nameEditor = context.contacts.nameEditor(for: friendItem)
                        } label: {
                            HStack(spacing: 12) {
                                cardRowIcon("pencil", tint: .blue)
                                Text("备注名")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                Text(remarkPreview(profile: profile))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("编辑备注")
                        .accessibilityIdentifier("im.user.edit-note")

                        if handle != nil {
                            Divider().padding(.leading, 58)
                        }
                    }

                    if let handle {
                        Button {
                            copyHandle(handle)
                        } label: {
                            HStack(spacing: 12) {
                                cardRowIcon("at", tint: .indigo)
                                Text("公开 ID")
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                Text(copiedHandle ? "已复制" : handle)
                                    .font(.subheadline)
                                    .foregroundStyle(copiedHandle ? Color.green : Color.secondary)
                                    .lineLimit(1)
                                Image(systemName: copiedHandle ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(copiedHandle ? Color.green : Color.secondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func remarkPreview(profile: UserPresentation) -> String {
        let publicName = profile.identity?.displayName ?? knownIdentity?.displayName
        if let name = profile.name, !name.isEmpty, name != publicName {
            return name
        }
        return "未设置"
    }

    // MARK: - Status & Retry Card

    @ViewBuilder
    private func statusFeedbackCard(_ actions: UserProfileActionStore) -> some View {
        if actions.pending || actions.feedback != nil || actions.retryWorkID != nil {
            profileCard {
                VStack(alignment: .leading, spacing: 10) {
                    if actions.pending {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在处理关系变更…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if let feedback = actions.feedback {
                        Label(feedback, systemImage: "info.circle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    if actions.retryWorkID != nil {
                        Button("重试操作") {
                            Task { await actions.retry() }
                        }
                        .font(.subheadline.weight(.semibold))
                        .disabled(actions.isUpdating)
                        .accessibilityIdentifier("im.user.retry")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
        }
    }

    // MARK: - Management Card

    @ViewBuilder
    private func managementCard(_ actions: UserProfileActionStore) -> some View {
        let showRemoveFriend = actions.relationship == .friend
        let showBlock = actions.relationship != nil && actions.relationship != .blocked
        let isBusy = actions.isUpdating || actions.pending

        if showRemoveFriend || showBlock {
            profileCard {
                VStack(spacing: 0) {
                    if showRemoveFriend {
                        Button(role: .destructive) {
                            confirmation = .relationship(.remove)
                        } label: {
                            HStack(spacing: 12) {
                                cardRowIcon("person.badge.minus", tint: .red)
                                Text("删除好友")
                                    .font(.body)
                                    .foregroundStyle(.red)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                        .accessibilityIdentifier("im.user.remove-friend")

                        if showBlock {
                            Divider().padding(.leading, 58)
                        }
                    }

                    if showBlock {
                        Button(role: .destructive) {
                            confirmation = .userBlock(.block)
                        } label: {
                            HStack(spacing: 12) {
                                cardRowIcon("hand.raised", tint: .red)
                                Text("屏蔽此人")
                                    .font(.body)
                                    .foregroundStyle(.red)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                        .accessibilityIdentifier("im.user.block")
                    }
                }
            }
        }
    }

    // MARK: - Visual Helpers

    private func profileCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .background(VisualStyle.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(VisualStyle.separator, lineWidth: 0.75)
            }
    }

    private func cardRowIcon(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(tint)
            .frame(width: 30, height: 30)
            .background(
                tint.opacity(colorScheme == .dark ? 0.20 : 0.11),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .accessibilityHidden(true)
    }

    private func copyHandle(_ handle: String) {
        PlatformClipboard.copy(handle)
        copiedHandle = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            copiedHandle = false
        }
    }

    private var knownIdentity: PublicIdentity? {
        identity ?? context?.contacts.item(userID: key.userID.rawValue)?.publicIdentity
    }

    private struct NameEditorPresentation: Identifiable { let store: NameEditorStore; var id: ObjectIdentifier { ObjectIdentifier(store) } }
}

private struct ProfileSecondaryActionStyle: ButtonStyle {
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(isEnabled ? tint : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(
                VisualStyle.surface,
                in: RoundedRectangle(cornerRadius: 17, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .strokeBorder(
                        isEnabled ? tint.opacity(colorScheme == .dark ? 0.35 : 0.22) : VisualStyle.separator,
                        lineWidth: 1
                    )
            }
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

private struct ProfileAvatarLightboxView: View {
    let image: PlatformImage
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            Image(platformImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
                    .padding(18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭头像预览")
        }
        .onTapGesture(perform: onClose)
    }
}

struct UserProfileTarget: Identifiable { let key: ProfileViewLookupKey; var id: ProfileViewLookupKey { key } }

/// A profile sheet owns its navigation flow. Opening a chat must not dismiss
/// the profile or replace the authenticated app's unrelated navigation path.
private struct UserProfilePresentation: ViewModifier {
    @Binding var target: UserProfileTarget?

    func body(content: Content) -> some View {
        content.sheet(item: $target) { target in
            UserProfileSheet(key: target.key)
                .platformSheetFrame(minWidth: 460, idealWidth: 500, minHeight: 520, idealHeight: 600)
        }
    }
}

extension View {
    func userProfileSheet(item: Binding<UserProfileTarget?>) -> some View {
        modifier(UserProfilePresentation(target: item))
    }
}
