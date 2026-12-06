import IMClientKit
import IMCore
import Observation
import SwiftUI

/// Shared navigation and actions; profile pixels still use the caller's authorized context.
struct UserInteractionContext {
    let contacts: ContactsStore
    let conversations: ConversationListStore
    let navigation: RootNavigationStore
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
    @State private var identity: PublicIdentity?
    @State private var actions: UserProfileActionStore?
    @State private var confirmation: SocialOperationAction?
    @State private var nameEditor: NameEditorStore?
    @State private var pageID = UUID()
    @State private var messageTask: Task<Void, Never>?
    @State private var messageFeedback: String?
    @State private var localNavigation = RootNavigationStore()
    @Environment(\.profileDirectory) private var profileDirectory
    @Environment(\.avatarImageStore) private var avatarImageStore
    @State private var directoryDisplay: ProfileDisplay?
    @State private var directoryAvatar: SendableImage?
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
                    .environment(\.resourceNavigation, profileNavigation)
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
        }
    }
    private var audience: ProfileAudience {
        switch key.context {
        case .directConversation: .directPeer
        case .relationship: .contact
        case .room(let room): .room(room)
        case .groupJoinReview(let room): .joinReview(room)
        }
    }

    private var profileContent: some View {
        Group {
            List {
                Section {
                    HStack(alignment: .center, spacing: 16) {
                        if let directoryAvatar {
                            Image(uiImage: directoryAvatar.image).resizable().scaledToFill()
                                .frame(width: 72, height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: 23.04))
                                .accessibilityHidden(true)
                        } else {
                            AuthorizedAvatarView(key: key, size: 72)
                        }
                        VStack(alignment: .leading, spacing: 7) {
                            Text(directoryDisplay?.name ?? knownIdentity?.displayName ?? "资料暂不可用")
                                .font(.title3.weight(.semibold))
                            Text(directoryDisplay?.handle ?? knownIdentity?.handle.description ?? "公开 ID 暂不可用")
                                .font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                            if let actions, actions.relationship != nil {
                                Text(actions.relationshipTitle)
                                    .font(.caption).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("im.user.relationship")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 12)
                    .listRowSeparator(.hidden)
                    if knownIdentity != nil, context != nil, actions?.relationship != .blocked {
                        messageAction
                            .listRowSeparator(.hidden)
                    }
                } footer: {
                    if let messageFeedback {
                        Text(messageFeedback).font(.footnote)
                            .accessibilityIdentifier("im.user.message.feedback")
                    }
                }
                if let context, let item = context.contacts.item(userID: key.userID.rawValue), item.relationship == .friend {
                    Section("资料设置") {
                        Button { nameEditor = context.contacts.nameEditor(for: item) } label: {
                            SettingsLabel(title: "编辑备注", symbol: "pencil")
                        }.accessibilityIdentifier("im.user.edit-note")
                    }
                }
                if let actions {
                    Section {
                        relationshipActions(actions)
                        if actions.relationship == .blocked {
                            Button { Task { await actions.submit(.userBlock(.unblock)) } } label: {
                                Label("解除屏蔽", systemImage: "person.crop.circle.badge.checkmark")
                            }.accessibilityIdentifier("im.user.unblock")
                        } else if actions.relationship != nil {
                            Button(role: .destructive) { confirmation = .userBlock(.block) } label: {
                                Label("屏蔽此人", systemImage: "hand.raised")
                            }.accessibilityIdentifier("im.user.block")
                        }
                    } header: {
                        Text("关系管理")
                    } footer: {
                        if actions.pending {
                            Label("正在处理…", systemImage: "clock")
                        } else if let feedback = actions.feedback {
                            Text(feedback)
                        }
                    }
                    .disabled(actions.isUpdating || actions.pending)
                    if actions.retryWorkID != nil {
                        Button("重试操作") { Task { await actions.retry() } }
                            .disabled(actions.isUpdating)
                            .accessibilityIdentifier("im.user.retry")
                    }
                }
            }
            .groupedPageSurface()
            .listRowSpacing(0)
            .listSectionSpacing(22)
            .navigationTitle("用户资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if usesNavigationStack { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
                ToolbarItem(placement: .topBarTrailing) { Button("刷新", systemImage: "arrow.clockwise") { Task { await actions?.refresh() } } }
            }
            .confirmationDialog(confirmation == .userBlock(.block) ? "屏蔽此人？" : "删除好友？", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible) {
                Button(confirmation == .userBlock(.block) ? "屏蔽" : "删除好友", role: .destructive) {
                    if let action = confirmation { confirmation = nil; Task { await actions?.submit(action) } }
                }
            } message: {
                Text(confirmation == .userBlock(.block) ? "屏蔽后，你们将无法发送新的私聊消息，已有好友关系也会解除。解除屏蔽不会自动恢复好友。" : "删除好友后，你们将不再是好友。")
            }
            .sheet(item: Binding(get: { nameEditor.map { NameEditorPresentation(store: $0) } }, set: { if $0 == nil { nameEditor = nil } })) { value in NameEditorView(store: value.store) }
            .task(id: key) {
                actions = context?.contacts.profileActions(for: key.userID)
                await actions?.run()
                guard let profileDirectory else { return }
                let subject = ProfileSubject.user(key.userID, audience)
                let resolved = await profileDirectory.resolve([subject])
                guard !Task.isCancelled else { return }
                directoryDisplay = resolved[subject]
                if let presentedIdentity = resolved[subject]?.identity { identity = presentedIdentity }
                guard let avatar = resolved[subject]?.avatar, let avatarImageStore else { return }
                let request = AvatarResourceRequest(key: avatar, roomID: key.context.authorizationRoomID, audience: audience)
                if let image = await avatarImageStore.image(for: request, pixels: 216) {
                    guard !Task.isCancelled else { return }
                    directoryAvatar = image
                }
            }
        }
        .authorPresentationPage(context: .list(pageID))
        .accessibilityIdentifier("im.user.profile")
    }
    @ViewBuilder private func relationshipActions(_ actions: UserProfileActionStore) -> some View {
        switch actions.relationship {
        case .stranger:
            Button("添加好友") { Task { await actions.submit(.relationship(.request)) } }
                .accessibilityIdentifier("im.user.add-friend")
        case .incoming:
            Button("接受好友申请") { Task { await actions.submit(.relationship(.accept)) } }
                .accessibilityIdentifier("im.user.accept")
            Button("拒绝申请", role: .destructive) { Task { await actions.submit(.relationship(.reject)) } }
        case .outgoing:
            Button("撤销好友申请") { Task { await actions.submit(.relationship(.remove)) } }
                .accessibilityIdentifier("im.user.cancel-request")
        case .friend:
            Button(role: .destructive) { confirmation = .relationship(.remove) } label: {
                Label("删除好友", systemImage: "person.badge.minus")
            }.accessibilityIdentifier("im.user.remove-friend")
        case .blocked, nil: EmptyView()
        }
    }

    private var knownIdentity: PublicIdentity? {
        identity ?? context?.contacts.item(userID: key.userID.rawValue)?.publicIdentity
    }

    @ViewBuilder private var messageAction: some View {
        Button {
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
        } label: {
            HStack {
                Label("发消息", systemImage: "bubble.left")
                if messageTask != nil { ProgressView().tint(.white) }
            }
        }
        .buttonStyle(PrimaryButtonStyle())
        .padding(.bottom, 8)
        .disabled(knownIdentity == nil || context == nil || messageTask != nil)
        .accessibilityIdentifier("im.user.message")
    }
    private struct NameEditorPresentation: Identifiable { let store: NameEditorStore; var id: ObjectIdentifier { ObjectIdentifier(store) } }
}

struct UserProfileTarget: Identifiable { let key: ProfileViewLookupKey; var id: ProfileViewLookupKey { key } }

/// A profile sheet owns its navigation flow. Opening a chat must not dismiss
/// the profile or replace the authenticated app's unrelated navigation path.
private struct UserProfilePresentation: ViewModifier {
    @Binding var target: UserProfileTarget?

    func body(content: Content) -> some View {
        content.sheet(item: $target) { target in
            UserProfileSheet(key: target.key)
        }
    }
}

extension View {
    func userProfileSheet(item: Binding<UserProfileTarget?>) -> some View {
        modifier(UserProfilePresentation(target: item))
    }
}
