import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit

/// 会话详情内的群公告横幅。
///
/// 展示最新公告摘要，点击后进入编辑页；横幅本身不发起网络请求。
struct GroupAnnouncementBanner: View {
    let announcement: ClientGroupAnnouncement
    let edit: () -> Void

    var body: some View {
        Button(action: edit) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "megaphone.fill")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("群公告")
                        .font(.caption.weight(.semibold))
                    Text(announcement.body)
                        .font(.subheadline)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(0.08))
        .accessibilityLabel("群公告")
        .accessibilityValue(announcement.body)
        .accessibilityHint("打开群公告详情")
        .accessibilityIdentifier("im.group.announcement.banner")
    }
}

/// 群公告编辑页。
///
/// 保存前只做长度与空内容校验，最终权限与版本冲突仍由服务端裁决。
struct GroupAnnouncementSheet: View {
    @State private var announcementPath = NavigationPath()

    @Bindable var store: GroupManagementStore
    @Environment(\.dismiss) private var dismiss
    @State private var announcementText: String
    @State private var confirmsClear = false

    init(store: GroupManagementStore) {
        self.store = store
        _announcementText = State(initialValue: store.groupAnnouncement?.body ?? "")
    }

    var body: some View {
        NavigationStack(path: $announcementPath) {
            Form {
                Section("公告内容") {
                    TextEditor(text: $announcementText)
                        .frame(minHeight: 160)
                        .accessibilityLabel("群公告内容")
                        .accessibilityIdentifier("im.group.announcement.body")
                    Text("最多 \(GroupAnnouncementCommand.maximumUTF8Bytes) 字节。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let announcement = store.groupAnnouncement, !announcement.body.isEmpty {
                    Button("清除群公告", role: .destructive) { confirmsClear = true }
                        .disabled(store.isSavingGroupAnnouncement)
                        .accessibilityIdentifier("im.group.announcement.clear")
                }
                if let feedback = store.feedback {
                    Section { Text(feedback).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("群公告")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("清除群公告？", isPresented: $confirmsClear, titleVisibility: .visible) {
                Button("清除群公告", role: .destructive) {
                    Task { if await store.clearGroupAnnouncement() { dismiss() } }
                }
                Button("取消", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .accessibilityIdentifier("im.group.announcement.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let updatedBody = announcementText
                        Task {
                            if await store.saveGroupAnnouncement(updatedBody) { dismiss() }
                        }
                    }
                    .disabled(announcementText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSavingGroupAnnouncement)
                    .accessibilityValue(store.isSavingGroupAnnouncement ? "正在保存群公告" : "")
                    .accessibilityIdentifier("im.group.announcement.save")
                }
            }
        }
    }
}

/// 群权限编辑页。
///
/// 按角色（管理员/普通成员）分别编辑权限集合，
/// 并以策略修订作为乐观并发栅栏提交。
struct GroupPermissionsSheet: View {
    @State private var permissionsPath = NavigationPath()

    @Bindable var store: GroupManagementStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedRole: RoomMembershipRole = .admin
    @State private var selectedPermissions: Set<GroupPermission> = []
    @State private var editingPolicy: ClientGroupRolePolicy?

    var body: some View {
        NavigationStack(path: $permissionsPath) {
            Form {
                if store.isLoadingGroupRolePolicies || store.isLoadingGroupMembers {
                    Section { ProgressView("正在读取群权限…") }
                } else {
                    Section("角色") {
                        Picker("编辑角色", selection: $selectedRole) {
                            Text("管理员").tag(RoomMembershipRole.admin)
                            Text("普通成员").tag(RoomMembershipRole.member)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: selectedRole) { _, _ in loadSelectedPolicy() }
                        if let editingPolicy {
                            Text("当前策略版本 \(editingPolicy.revision)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if selectedPolicy != editingPolicy {
                                Button("重新载入最新权限") { loadSelectedPolicy() }
                            }
                        }
                    }
                    recoverySection
                    Section("允许的操作") {
                        ForEach(GroupPermission.allCases, id: \.self) { permission in
                            Toggle(permission.title, isOn: binding(for: permission))
                                .disabled(!canEditPolicy)
                                .accessibilityIdentifier("im.group.permission.\(selectedRole.rawValue).\(permission.rawValue)")
                        }
                    }
                    if store.groupActorRole != "群主" {
                        Section {
                            Text("只有群主可以提交角色权限策略；服务端也会再次验证权限和版本。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let feedback = store.feedback {
                        Section { Text(feedback).foregroundStyle(.secondary) }
                    }
                }
            }
            .navigationTitle("群权限")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("im.group.permissions.close")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let policy = editingPolicy else { return }
                        let permissions = selectedPermissions
                        Task {
                            if await store.saveGroupRolePolicy(policy, permissions: permissions) { dismiss() }
                        }
                    }
                    .disabled(!canEditPolicy || store.isSavingGroupRolePolicy || store.groupActorRole != "群主")
                    .accessibilityValue(store.isSavingGroupRolePolicy ? "正在保存群权限策略" : "")
                    .accessibilityIdentifier("im.group.permissions.save")
                }
            }
            .onChange(of: store.groupRolePolicyState) { _, _ in
                if selectedPolicy == nil || store.groupRolePolicyState.recovery == .unavailable {
                    editingPolicy = nil
                    selectedPermissions = []
                } else if editingPolicy == nil { loadSelectedPolicy() }
            }
            .task {
                await store.loadGroupRolePolicies()
                await store.loadGroupMembers(reset: true)
                loadSelectedPolicy()
            }
        }
    }

    private var canEditPolicy: Bool {
        switch store.groupRolePolicyState.recovery {
        case .unavailable, .waitingForSynchronization: false
        default: editingPolicy != nil
        }
    }

    @ViewBuilder
    private var recoverySection: some View {
        if store.groupRolePolicyState.recovery != .ready {
            Section("权限同步") {
                switch store.groupRolePolicyState.recovery {
                case .unavailable:
                    Text("当前无法读取此群的权限。")
                case .waitingForSynchronization:
                    Text("正在同步会话，完成后将继续获取权限。")
                case .needed:
                    Text("尚未取得完整权限策略。")
                    retryRecoveryButton
                case .pending:
                    Text("权限同步请求已保存，连接可用后会继续。")
                case .paused:
                    Text("权限同步已暂停，请重试。")
                    retryRecoveryButton
                case .ready:
                    EmptyView()
                }
                if store.policyRecoveryAction == .failed {
                    Text("暂时无法确认同步状态，请重试。")
                }
            }
            .accessibilityIdentifier("im.group.permissions.recovery")
        }
    }

    private var retryRecoveryButton: some View {
        Button("请求同步权限") { Task { await store.retryGroupRolePolicyRecovery() } }
            .disabled(store.policyRecoveryAction == .requesting)
            .accessibilityValue(store.policyRecoveryAction == .requesting ? "正在请求同步" : "")
            .accessibilityHint("请求更新此群的权限策略")
            .accessibilityIdentifier("im.group.permissions.retry-recovery")
    }

    private var selectedPolicy: ClientGroupRolePolicy? {
        store.groupRolePolicies.first(where: { $0.role == selectedRole })
    }

    private func binding(for permission: GroupPermission) -> Binding<Bool> {
        .init(
            get: { selectedPermissions.contains(permission) },
            set: { isAllowed in
                if isAllowed { selectedPermissions.insert(permission) }
                else { selectedPermissions.remove(permission) }
            }
        )
    }

    private func loadSelectedPolicy() {
        editingPolicy = selectedPolicy
        selectedPermissions = editingPolicy?.permissions ?? []
    }
}

extension GroupPermission {
    var title: String {
        switch self {
        case .sendMessages: "发送消息"
        case .inviteMembers: "邀请成员"
        case .removeMembers: "移除成员"
        case .changeMemberRoles: "修改成员角色"
        case .pinMessages: "置顶消息"
        case .manageAnnouncements: "管理群公告"
        case .moderateMessages: "审核消息"
        case .muteMembers: "禁言成员"
        }
    }
}

/// 单条消息的群已读详情页。
///
/// 展示已读成员列表并支持按游标继续加载。
struct GroupReadReceiptsSheet: View {
    @State private var readReceiptsPath = NavigationPath()

    @Environment(\.dismiss) private var dismiss
    let store: GroupReadReceiptStore
    let message: ConversationMessageItem
    @State private var profilePageID = UUID()
    @State private var readRequest = ReadRequest(reset: true)

    private struct ReadRequest: Equatable {
        let id = UUID()
        let reset: Bool
    }

    var body: some View {
        NavigationStack(path: $readReceiptsPath) {
            Group {
                if let page = store.page, page.messageID.rawValue == message.id {
                    List {
                        Section("已读成员") {
                            if store.hasEarlierReaders {
                                Button("返回列表开头") { readRequest = .init(reset: true) }
                            }
                            ForEach(page.readers, id: \.userID) { reader in
                                if let key = store.presentationKey(for: reader.userID) {
                                    AuthorizedAvatarView(key: key, showsName: true)
                                        .accessibilityValue("已读")
                                }
                            }
                            if page.nextCursor != nil {
                                Button("加载更多") { readRequest = .init(reset: false) }
                                    .disabled(store.isLoading)
                                    .accessibilityIdentifier("im.message.group-readers.more.\(message.id)")
                            }
                        }
                    }
                } else if store.isLoading {
                    ProgressView("正在读取已读详情…")
                } else if let feedback = store.feedback {
                    ContentUnavailableView("无法读取已读详情", systemImage: "exclamationmark.triangle", description: Text(feedback))
                } else {
                    ContentUnavailableView("暂无已读记录", systemImage: "checkmark.circle")
                }
            }
            .navigationTitle("已读详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { readRequest = .init(reset: true) }
                        .disabled(store.isLoading)
                }
            }
            .task(id: readRequest) { await store.loadReaders(for: message, reset: readRequest.reset) }
        }
        .id(message.id)
        .authorPresentationPage(context: .list(profilePageID))
    }
}

/// 群成员管理页。
///
/// 提供成员列表、成员增删与角色调整入口，所有变更都以任务串行化。
struct GroupMembersSheet: View {
    @State private var addMemberPath = NavigationPath()

    @State private var lifecyclePath = NavigationPath()

    @State private var membersPath = NavigationPath()

    @Environment(\.userInteractionContext) private var userContext
    @State private var addingMember = false
    @State private var choosingFriend = false
    @Bindable var store: GroupManagementStore
    @Environment(\.dismiss) private var dismiss
    @State private var userProfile: UserProfileTarget?
    @State private var newMemberUserID = ""
    @State private var presentedAlert: PresentedAlert?
    @State private var membershipChangeTask: Task<Void, Never>?
    @State private var moderationTask: Task<Void, Never>?
    @State private var pendingModeratedRemoval: GroupMemberItem?
    @State private var profilePageID = UUID()

    private enum PresentedSheet: Identifiable {
        case lifecycle(GroupManagementStore.GroupLifecycleProposal)
        case addMember
        case moderatedRemoval(GroupMemberItem)
        case userProfile(UserProfileTarget)

        var id: String {
            switch self {
            case .lifecycle(let proposal): "lifecycle-\(proposal.id)"
            case .addMember: "add-member"
            case .moderatedRemoval(let member): "moderated-\(member.id)"
            case .userProfile(let target): "profile-" + String(describing: target.id)
            }
        }
    }

    private enum PresentedAlert: Identifiable {
        case confirmLeave
        case removeMember(GroupMemberItem)

        var id: String {
            switch self {
            case .confirmLeave: "confirm-leave"
            case .removeMember(let member): "remove-\(member.id)"
            }
        }
    }

    private var alertTitle: String {
        switch presentedAlert {
        case .confirmLeave: "确认退出群聊？"
        case .removeMember: "移出这位成员？"
        case nil: ""
        }
    }

    private var presentedSheetBinding: Binding<PresentedSheet?> {
        Binding(
            get: {
                if let userProfile { return .userProfile(userProfile) }
                if let pendingModeratedRemoval { return .moderatedRemoval(pendingModeratedRemoval) }
                if let proposal = store.groupLifecycleProposal { return .lifecycle(proposal) }
                if addingMember { return .addMember }
                return nil
            },
            set: { value in
                switch value {
                case .lifecycle:
                    break
                case .addMember:
                    addingMember = value != nil
                case .moderatedRemoval(let member):
                    pendingModeratedRemoval = member
                case .userProfile(let target):
                    userProfile = target
                case nil:
                    addingMember = false
                    pendingModeratedRemoval = nil
                    store.groupLifecycleProposal = nil
                    userProfile = nil
                }
            }
        )
    }

    var body: some View {
        NavigationStack(path: $membersPath) {
            List {
                if store.canAddGroupMembers {
                    Section {
                        Button("添加群成员", systemImage: "person.badge.plus") { addingMember = true }
                            .accessibilityIdentifier("im.group.members.add-open")
                    }
                }
                Section("群成员（\(store.groupMembers.count)\(store.canLoadMoreGroupMembers ? "+" : "")）") {
                if store.hasEarlierGroupMembers {
                    Button("返回成员列表开头") { Task { await store.loadGroupMembers(reset: true) } }
                }
                ForEach(store.groupMembers) { member in
                    HStack {
                        if let user = try? UserID(member.id), let key = store.groupPresentationKey(for: user) {
                            Button { userProfile = .init(key: key) } label: {
                                HStack(spacing: 12) {
                                    if let image = store.memberAvatar(for: member) {
                                        Image(uiImage: image.image).resizable().scaledToFill()
                                            .frame(width: 44, height: 44)
                                            .clipShape(RoundedRectangle(cornerRadius: 14.08))
                                            .accessibilityHidden(true)
                                    } else {
                                        AuthorizedAvatarView(key: key, size: 44)
                                    }
                                    if let display = store.memberDisplay(for: member) {
                                        Text(display.name ?? "成员").font(.body).foregroundStyle(.primary)
                                    } else {
                                        AuthorizedProfileNameView(key: key).font(.body).foregroundStyle(.primary)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                                .buttonStyle(.plain).accessibilityLabel("查看成员资料")
                        }
                        Spacer()
                        Text(member.role).foregroundStyle(.secondary)
                        if store.canChangeGroupMemberRole(member) || store.canRemoveGroupMember(member) {
                            Menu {
                                if store.canManageGroupLifecycle && member.role != "群主" {
                                    Button("转让群主", systemImage: "person.crop.circle.badge.checkmark") { store.prepareOwnershipTransfer(to: member) }
                                        .accessibilityIdentifier("im.group.member.transfer.\(member.id)")
                                }
                                if store.canChangeGroupMemberRole(member) {
                                    Button("设为管理员", systemImage: "person.badge.key") { runRoleChange(member, role: .admin) }
                                        .disabled(member.role == "管理员")
                                    Button("设为普通成员", systemImage: "person") { runRoleChange(member, role: .member) }
                                        .disabled(member.role == "成员")
                                }
                                if store.canRemoveGroupMember(member) {
                                    Button("禁言 1 小时", systemImage: "bell.slash") { runMute(member) }
                                    Button("移出群聊", systemImage: "person.badge.minus", role: .destructive) { presentedAlert = .removeMember(member) }
                                    Button("管理员移除（填写原因）", role: .destructive) { pendingModeratedRemoval = member }
                                }
                            } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(minWidth: 44, minHeight: 44) }
                            .disabled(store.isLoadingGroupMembers || store.isChangingGroupMembership || store.isApplyingGroupModeration)
                            .accessibilityLabel("管理此成员")
                            .accessibilityIdentifier("im.group.member.actions.\(member.id)")
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("im.group.member.\(member.id)")
                }
                }
                if store.canLeaveGroup {
                    Section {
                        Button("退出群聊", role: .destructive) { presentedAlert = .confirmLeave }
                            .disabled(store.isChangingGroupMembership || store.isApplyingGroupModeration)
                            .accessibilityIdentifier("im.group.members.leave")
                    }
                } else if store.groupActorRole == "群主" {
                    Section {
                        Text("可在成员菜单中转让群主，转让后你将成为普通成员并可退出。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("解散群聊", role: .destructive) { store.prepareGroupDissolution() }
                            .disabled(!store.canManageGroupLifecycle)
                            .accessibilityIdentifier("im.group.members.dissolve")
                    }
                }
                if store.canLoadMoreGroupMembers {
                    Button("加载更多") { Task { await store.loadGroupMembers() } }
                        .disabled(store.isLoadingGroupMembers)
                        .accessibilityIdentifier("im.group.members.load-more")
                }
                if let feedback = store.groupMemberFeedback {
                    Text(feedback).foregroundStyle(.secondary)
                        .onAppear { announceAccessibilityAnnouncement(feedback) }
                        .onChange(of: feedback) { _, updatedFeedback in
                            announceAccessibilityAnnouncement(updatedFeedback)
                        }
                        .accessibilityIdentifier("im.group.members.feedback")
                }
            }
            .accessibilityIdentifier("im.group.members.sheet")
            .overlay {
                if store.isLoadingGroupMembers, store.groupMembers.isEmpty, store.groupMemberFeedback == nil {
                    ProgressView("正在读取成员…")
                }
            }
            .navigationTitle("群成员")
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear {
                membershipChangeTask?.cancel()
                moderationTask?.cancel()
                store.groupLifecycleProposal = nil
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("im.group.members.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新", systemImage: "arrow.clockwise") { Task { await store.loadGroupMembers(reset: true) } }
                        .disabled(store.isLoadingGroupMembers)
                        .accessibilityValue(store.isLoadingGroupMembers ? "正在读取成员" : "")
                }
            }
            .alert(alertTitle,
                   isPresented: Binding(get: { presentedAlert != nil }, set: { if !$0 { presentedAlert = nil } }),
                   presenting: presentedAlert) { alert in
                switch alert {
                case .confirmLeave:
                    Button("退出群聊", role: .destructive) { presentedAlert = nil; runLeaveGroup() }
                    Button("取消", role: .cancel) { presentedAlert = nil }
                case .removeMember(let member):
                    Button("移出群聊", role: .destructive) {
                        presentedAlert = nil
                        runMembershipChange(target: member.id, action: .remove)
                    }
                    Button("取消", role: .cancel) { presentedAlert = nil }
                }
            } message: { alert in
                switch alert {
                case .confirmLeave: Text("退出后将不能接收或发送该群的新消息。")
                case .removeMember: Text("移出后，对方将无法接收该群的新消息。")
                }
            }
            .refreshable { await store.loadGroupMembers(reset: true) }
            .task { await store.loadGroupMembers(reset: true) }
            .sheet(item: presentedSheetBinding) { presented in
            switch presented {
            case .lifecycle(let proposal):
                    NavigationStack(path: $lifecyclePath) {
                        Form {
                            if proposal.isDissolution {
                                Text("所有成员都将退出，不能再发送或接收该群消息，原邀请将失效。解散后无法恢复。")
                            } else if case .transferOwnership(let target, _) = proposal.action,
                                      let key = store.groupPresentationKey(for: target) {
                                Section("接任群主") { AuthorizedProfileNameView(key: key) }
                                Text("转让后你将成为普通成员，可以继续留在群中或自行退出。")
                            }
                            Button(proposal.isDissolution ? "确认解散群聊" : "确认转让群主", role: .destructive) { runLifecycle(proposal) }
                                .accessibilityIdentifier("im.group.lifecycle.confirm")
                            Button("取消", role: .cancel) { store.groupLifecycleProposal = nil }
                        }
                        .navigationTitle(proposal.isDissolution ? "解散群聊" : "转让群主")
                        .navigationBarTitleDisplayMode(.inline)
                    }
            case .addMember:
                    NavigationStack(path: $addMemberPath) {
                        Form {
                        Section("添加成员") {
                            if userContext != nil {
                                Button("从好友中选择", systemImage: "person.badge.plus") { choosingFriend = true }
                                    .sheet(isPresented: $choosingFriend) {
                                        if let context = userContext {
                                            FriendPickerView(store: context.contacts, maximumSelection: 1, excludedUserIDs: Set(store.groupMembers.map(\.id))) { handles in newMemberUserID = handles.first ?? "" }
                                        }
                                    }
                            }
                            TextField("成员公开 ID（@handle）", text: $newMemberUserID)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .disabled(
                                    store.isLoadingGroupMembers
                                        || store.isChangingGroupMembership
                                        || store.isApplyingGroupModeration
                                )
                                .accessibilityIdentifier("im.group.members.add-input")
                            Button("添加") {
                                let target = newMemberUserID
                                runMembershipChange(target: target, action: .add)
                            }
                            .disabled(
                                store.isLoadingGroupMembers
                                    || store.isChangingGroupMembership
                                    || store.isApplyingGroupModeration
                                    || newMemberUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                            .accessibilityValue(
                                store.isChangingGroupMembership || store.isApplyingGroupModeration
                                    ? "正在保存成员变更"
                                    : ""
                            )
                            .accessibilityIdentifier("im.group.members.add")
                        }
                        }
                        .navigationTitle("添加群成员").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { addingMember = false } } }
                    }
            case .moderatedRemoval(let member):
                GroupMemberRemovalConfirmation(key: (try? UserID(member.id)).flatMap(store.groupPresentationKey)) {
                    pendingModeratedRemoval = nil
                    runModeratedRemoval(member)
                }
            case .userProfile(let target):
                UserProfileSheet(key: target.key)
            }
        }
        }
        .authorPresentationPage(context: .list(profilePageID))
    }

    private func runLifecycle(_ proposal: GroupManagementStore.GroupLifecycleProposal) {
        guard membershipChangeTask == nil else { return }
        membershipChangeTask = Task {
            defer { membershipChangeTask = nil }
            await store.confirmGroupLifecycle(proposal)
        }
    }

    private func runLeaveGroup() {
        guard membershipChangeTask == nil else { return }
        membershipChangeTask = Task {
            _ = await store.leaveGroup()
            guard !Task.isCancelled else { return }
            membershipChangeTask = nil
        }
    }

    private func runMembershipChange(target: String, action: RoomMembershipAction) {
        guard membershipChangeTask == nil else { return }
        membershipChangeTask = Task {
            let saved=await store.changeGroupMembership(targetUserID:target,action:action)
            if saved,action == .add,newMemberUserID==target { newMemberUserID=""; addingMember = false }
            guard !Task.isCancelled else { return }
            membershipChangeTask = nil
        }
    }

    private func runRoleChange(_ member: GroupMemberItem, role: RoomMembershipRole) {
        guard membershipChangeTask == nil else { return }
        membershipChangeTask = Task {
            await store.changeGroupMemberRole(member, to: role)
            guard !Task.isCancelled else { return }
            membershipChangeTask = nil
        }
    }

    private func runMute(_ member: GroupMemberItem) {
        guard moderationTask == nil else { return }
        moderationTask = Task {
            await store.muteGroupMember(member)
            guard !Task.isCancelled else { return }
            moderationTask = nil
        }
    }

    private func runModeratedRemoval(_ member: GroupMemberItem) {
        guard moderationTask == nil else { return }
        moderationTask = Task {
            await store.removeGroupMemberByModerator(member)
            guard !Task.isCancelled else { return }
            moderationTask = nil
        }
    }
}

/// A real sheet keeps the selected member's name reactive to lease expiry and
/// invalidation. Native confirmation text would capture a stale private string.
private struct GroupMemberRemovalConfirmation: View {
    @State private var removalConfirmationPath = NavigationPath()

    @Environment(\.dismiss) private var dismiss
    @State private var profilePageID = UUID()
    let key: ProfileViewLookupKey?
    let remove: @MainActor () -> Void

    var body: some View {
        NavigationStack(path: $removalConfirmationPath) {
            Form {
                Section("所选成员") {
                    if let key { AuthorizedAvatarView(key: key, showsName: true) }
                    else { Text("成员资料暂不可用") }
                }
                Section {
                    Text("该成员将被移出群聊，操作会写入管理员审计记录。")
                    Button("管理员移除", role: .destructive, action: remove)
                        .accessibilityIdentifier("im.group.member.moderated-remove.confirm")
                }
            }
            .navigationTitle("确认移除成员")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .authorPresentationPage(context: .list(profilePageID))
        .presentationDetents([.medium, .large])
    }
}

/// 通过 VoiceOver 播报一条无障碍提示。
///
/// 仅在 VoiceOver 正在运行时才会发送通知，避免在未开启读屏时产生无效副作用。
///
/// - Parameter message: 待播报的文案。
@MainActor
func announceAccessibilityAnnouncement(_ message: String) {
    guard UIAccessibility.isVoiceOverRunning else { return }
    UIAccessibility.post(notification: .announcement, argument: message)
}
