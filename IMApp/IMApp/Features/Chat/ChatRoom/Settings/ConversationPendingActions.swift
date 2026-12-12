import IMClientKit
import IMCore
import SwiftUI

/// 完成记录仍用于权限刷新和去重。设置页只展示用户能处理的操作。
struct ConversationPendingActions: View {
    let store: ConversationDetailStore

    var body: some View {
        let group = store.groupManagement
        let capabilities = group.groupCapabilityPending.filter {
            $0.work?.canResumeInSettings ?? ($0.confirmationRequired || $0.preparationState == .ready)
        }
        let members = group.membershipPending.filter {
            $0.work?.canResumeInSettings ?? ($0.confirmationRequired || $0.preparationState == .ready)
        }
        let administration = group.memberAdministrationPending.filter {
            $0.work?.canResumeInSettings ?? ($0.confirmationRequired || $0.preparationState == .ready)
        }
        let removals = group.messageRemovalPending.filter { $0.work.canResumeInSettings }
        let edits = store.messageMutations.filter { $0.work.canResumeInSettings }
        let forwards = store.forwardPlans.filter {
            !$0.work.execution.isTerminal && (!$0.cancellationRequested || $0.work.canResumeInSettings)
        }
        let needsGroupAction = !capabilities.isEmpty || !members.isEmpty || !administration.isEmpty || !removals.isEmpty
        if needsGroupAction || store.readSyncNeedsAttention || !store.readSyncArchives.isEmpty ||
            !edits.isEmpty || !forwards.isEmpty {
            Section("待处理") {
                readActions
                ForEach(edits, id: \.work.id) { item in
                    Button("重试同步消息修改") { Task { await store.resumeMessageMutation(item.work.id) } }
                        .disabled(store.resumingMutationID != nil)
                        .accessibilityIdentifier("im.messageMutation.resume.\(item.work.id.uuidString)")
                }
                if !edits.isEmpty, let feedback = store.mutationSyncFeedback { Text(feedback) }
                ForEach(forwards, id: \.work.id) { plan in
                    VStack(alignment: .leading, spacing: 8) {
                        Text("转发消息 · 已发送 \(plan.succeeded) 条，待确认 \(plan.unresolved) 条")
                        HStack {
                            if plan.work.canResumeInSettings {
                                Button("继续确认") { Task { await store.resumeForwardPlan(plan.work.id) } }
                            }
                            if !plan.cancellationRequested {
                                Button("停止剩余转发", role: .destructive) {
                                    Task { await store.cancelRemainingForwardPlan(plan.work.id) }
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                    .disabled(store.changingForwardPlanID != nil)
                }
                if !forwards.isEmpty, let feedback = store.forwardSyncFeedback { Text(feedback) }
                ForEach(capabilities, id: \.id) { item in
                    groupAction(item.intent.action.settingsTitle, work: item.work, confirm: item.confirmationRequired) {
                        if item.work != nil { await group.continueGroupCapability(item) }
                        else { await group.prepareGroupCapabilityReconfirmation(item) }
                    } discard: { await group.discardGroupCapability(item) }
                }
                ForEach(members, id: \.id) { item in
                    groupAction(item.intent.action == .add ? "添加成员" : "移除成员",
                                target: item.intent.targetUserID, work: item.work, confirm: item.confirmationRequired) {
                        await group.continueMembership(item)
                    } discard: { await group.discardMembership(item) }
                }
                ForEach(administration, id: \.id) { item in
                    groupAction(item.intent.action == .remove ? "移除成员" : "成员禁言",
                                target: item.intent.targetUserID, work: item.work, confirm: item.confirmationRequired) {
                        await group.continueMemberAdministration(item)
                    } discard: { await group.discardMemberAdministration(item) }
                }
                ForEach(removals, id: \.work.id) { item in
                    Button("重试确认消息移除") { Task { await group.resumeMessageRemoval(item.work.id) } }
                }
                if (!capabilities.isEmpty || !removals.isEmpty), let feedback = group.feedback { Text(feedback) }
                if (!members.isEmpty || !administration.isEmpty), let feedback = group.groupMemberFeedback { Text(feedback) }
            }
        }
    }

    @ViewBuilder private var readActions: some View {
        if store.readSyncNeedsAttention || !store.readSyncArchives.isEmpty {
            Group {
                if store.readSyncNeedsAttention {
                    Button("继续同步已读状态") { Task { await store.resumeReadSync() } }
                        .accessibilityIdentifier("im.readSync.resume")
                    if store.readSyncArchiveCandidate != nil {
                        Button("暂停并归档本次同步") { Task { await store.archiveUnavailableReadSync() } }
                    }
                }
                ForEach(store.readSyncArchives) { archive in
                    Button("恢复已读同步 · \(archive.archivedAt.formatted(date: .abbreviated, time: .shortened))") {
                        Task { await store.restoreReadSyncArchive(archive.id) }
                    }
                }
                if let feedback = store.readSyncFeedback { Text(feedback) }
            }
            .disabled(store.isResumingReadSync)
        }
    }

    private func groupAction(_ title: String, target: UserID? = nil, work: OperationWork?, confirm: Bool,
                             resume: @escaping @MainActor () async -> Void,
                             discard: @escaping @MainActor () async -> Void) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(title)
                if let target, let key = store.groupManagement.groupPresentationKey(for: target) {
                    AuthorizedProfileNameView(key: key).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if work != nil || confirm {
                Button(work == nil ? "重新确认" : "重试") { Task { await resume() } }
            }
            if work == nil {
                Button("取消", role: .destructive) { Task { await discard() } }
            }
        }
        .buttonStyle(.borderless)
    }
}

private extension OperationWork {
    var canResumeInSettings: Bool { !execution.isTerminal && scheduling == .needsAttention }
}

private extension GroupCapabilityAction {
    var settingsTitle: String {
        switch self {
        case .pin: "消息置顶"
        case .announcement: "群公告"
        case .rolePermissions: "群权限"
        case .memberRole: "成员角色"
        case .transferOwnership: "群主转让"
        case .dissolve: "解散群聊"
        }
    }
}

struct GroupActionConfirmation: View {
    let store: GroupManagementStore
    let proposal: GroupManagementStore.GroupCapabilityReconfirmation

    var body: some View {
        NavigationStack {
            Form {
                Section(proposal.action.settingsTitle) {
                    switch proposal.action {
                    case .pin(_, let desired, _): Text(desired ? "将这条消息置顶" : "取消这条消息的置顶")
                    case .announcement(let body, _): Text(body.isEmpty ? "清除群公告" : body)
                    case .rolePermissions(let role, let permissions, _):
                        Text(role == .admin ? "管理员" : "普通成员")
                        Text(permissions.isEmpty ? "不授予群权限" : permissions.map(\.title).sorted().joined(separator: "、"))
                    case .transferOwnership(let target, _):
                        if let key = store.groupPresentationKey(for: target) {
                            LabeledContent("新群主") { AuthorizedProfileNameView(key: key) }
                        }
                        Text("转让后，你将成为普通成员。")
                    case .dissolve: Text("所有成员都将退出群聊，解散后无法恢复。")
                    case .memberRole(let target, let role, _):
                        if let key = store.groupPresentationKey(for: target) { AuthorizedProfileNameView(key: key) }
                        Text(role == .admin ? "设为管理员" : "设为普通成员")
                    }
                }
            }
            .groupedPageSurface()
            .navigationTitle("确认群操作")
            .platformInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回") { store.groupCapabilityReconfirmation = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认提交") { Task { await store.confirmGroupCapability(proposal) } }
                }
            }
        }
    }
}
