import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import AVKit
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

struct ConversationDetailView: View {
    @Environment(\.accountResourceLibrary) private var resourceLibrary
    @State private var groupCapabilityPath = NavigationPath()

    private enum PresentedDetailSheet: Identifiable {
        case groupReadReceipts(ConversationMessageItem)
        case edit(ConversationMessageItem)
        case forward
        case groupAnnouncement

        var id: String {
            switch self {
            case .groupReadReceipts(let message):
                "groupReadReceipts-\(message.id)"
            case .edit(let message):
                "edit-\(message.id)"
            case .forward:
                "forward"
            case .groupAnnouncement:
                "groupAnnouncement"
            }
        }
    }

    private enum PresentedSheet: Identifiable {
        case detail(PresentedDetailSheet)
        case groupCapability(GroupManagementStore.GroupCapabilityReconfirmation)

        var id: String {
            switch self {
            case .detail(let sheet): "detail-" + sheet.id
            case .groupCapability(let proposal): "group-capability-\(proposal.id)"
            }
        }
    }

    @Environment(\.userInteractionContext) private var userContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var timelineIsPresented = false
    @State private var visibleMessage: VisibleConversationMessage?
    @State private var peerActions: UserProfileActionStore?
    @Bindable var store: ConversationDetailStore
    @State private var presentedDetailSheet: PresentedDetailSheet?
    @State private var isPresentingAttachmentImporter = false
    @State private var isPresentingPhotoPicker = false
    @State private var originalPhotos = false
    @State private var confirmOriginalPhotos = false
    @State private var photoBatch = ChatPhotoBatch()
    @State private var isPresentingCamera = false
    @State private var isImportingPhotos = false
    @State private var photoSelectionLimit = 1
    @State private var focusedMessageID: String?
    @State private var showsMentionInput = false
    @State private var followsOwnSend = false
    @State private var latestScrollRequest = 0
    #if os(macOS)
    @State private var isDropTargeted = false
    #endif
    private let initiallyFocusedMessageID: String?

    init(store: ConversationDetailStore, initiallyFocusedMessageID: String? = nil) {
        self.store = store
        self.initiallyFocusedMessageID = initiallyFocusedMessageID
        _focusedMessageID = State(initialValue: initiallyFocusedMessageID)
    }

    private enum PresentedConfirmation: Identifiable {
        case removeMessage(GroupManagementStore.MessageRemovalProposal)
        case pin(PinnedMessageBaseline)

        var id: String {
            switch self {
            case .removeMessage(let proposal): "remove-\(proposal.id)"
            case .pin(let baseline): "pin-\(baseline.messageID)"
            }
        }
    }

    private var activeConfirmation: PresentedConfirmation? {
        if let proposal = store.groupManagement.messageRemovalProposal { return .removeMessage(proposal) }
        if let baseline = store.groupManagement.pendingPinBaseline { return .pin(baseline) }
        return nil
    }

    private var confirmationTitle: String {
        switch activeConfirmation {
        case .removeMessage: "管理移除这条消息？"
        case .pin(let baseline): baseline.isPinned ? "取消置顶这条消息？" : "置顶这条消息？"
        case nil: ""
        }
    }

    private var presentedSheetBinding: Binding<PresentedSheet?> {
        Binding(
            get: {
                if let proposal = store.groupManagement.groupCapabilityReconfirmation { return .groupCapability(proposal) }
                return presentedDetailSheet.map(PresentedSheet.detail)
            },
            set: { value in
                switch value {
                case .detail(let sheet):
                    presentedDetailSheet = sheet
                case .groupCapability:
                    break
                case nil:
                    presentedDetailSheet = nil
                    store.groupManagement.groupCapabilityReconfirmation = nil
                }
            }
        )
    }

    var body: some View {
        @Bindable var store = store
        @Bindable var groupManagement = store.groupManagement
        Group {
            switch store.state {
            case .loading:
                ProgressView(store.initialCatchUpState == .ready ? "正在加载消息…" : "正在同步最新消息…")
            case .failed:
                VStack(spacing: 12) {
                    ContentUnavailableView("无法读取本地消息", systemImage: "exclamationmark.triangle")
                    Button("重试") { Task { await store.refresh() } }
                }
            case .loaded:
                VStack(spacing: 0) {
                    if let peerActions, let key = store.presentationKey, peerActions.relationship != nil, peerActions.relationship != .friend {
                        HStack(spacing: 12) {
                            Text(peerActions.relationshipTitle).font(.footnote).foregroundStyle(.secondary)
                            Spacer()
                            Button(peerActions.relationship == .stranger ? "添加好友" : "查看资料") { userContext?.navigation.push(ConversationDetailDestination.profile(key)) }
                                .font(.footnote.weight(.semibold))
                                .accessibilityIdentifier("im.chat.relationship-action")
                        }.padding(.horizontal).padding(.vertical, 10)
                            .background(VisualStyle.surface)
                            .accessibilityIdentifier("im.chat.relationship-banner")
                    }
                    if store.readSyncNeedsAttention {
                        HStack {
                            Text("已读状态同步已暂停，本地阅读记录仍保留。")
                                .font(.footnote)
                            Button("继续同步") { Task { await store.resumeReadSync() } }
                                .disabled(store.isResumingReadSync)
                                .accessibilityIdentifier("im.readSync.resume")
                        }.padding()
                    }
                    if store.readSyncArchiveCandidate != nil {
                        VStack(alignment: .leading) {
                            Text("当前无法核对原已读结果。归档仅停止跟踪，不表示成功或失败。")
                                .font(.footnote)
                            Button("归档本次核对") { Task { await store.archiveUnavailableReadSync() } }
                                .disabled(store.isResumingReadSync)
                        }.padding(.horizontal)
                    }
                    if !store.readSyncArchives.isEmpty {
                        DisclosureGroup("已归档的已读核对（\(store.readSyncArchives.count)）") {
                            ForEach(store.readSyncArchives) { archive in
                                VStack(alignment: .leading) {
                                    Text("已读状态暂未同步")

                                    Button("重试同步") {
                                        Task { await store.restoreReadSyncArchive(archive.id) }
                                    }.disabled(store.isResumingReadSync)
                                }.font(.footnote)
                            }
                        }.padding(.horizontal)
                    }
                    if let feedback = store.readSyncFeedback {
                        Text(feedback).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }
                    ForEach(store.groupManagement.groupCapabilityPending,id:\.id) { pending in
                        HStack {
                            Text(groupCapabilityTitle(pending.intent.action))
                            if pending.work?.execution == .committed { Text("服务器已确认") }
                            else if pending.work?.execution == .closed { Text("服务器确认未执行") }
                            else if pending.work?.execution == .rejected || pending.work?.execution == .conflicted { Text("未执行，请刷新后重新操作") }
                            else if pending.work?.scheduling == .needsAttention {
                                Text("原操作结果待确认")
                                Button("重试") { Task { await store.groupManagement.continueGroupCapability(pending) } }
                            } else if pending.confirmationRequired {
                                Text("需要重新确认")
                                Button("查看并确认") { Task { await store.groupManagement.prepareGroupCapabilityReconfirmation(pending) } }
                            }
                            else { Text(pending.work==nil ? "正在准备操作" : "正在处理") }
                            if pending.work==nil { Button("取消确认") { Task { await store.groupManagement.discardGroupCapability(pending) } } }
                        }.font(.caption).padding(.horizontal)
                    }
                    ForEach(store.groupManagement.membershipPending,id:\.id) { pending in
                        HStack {
                            Text(pending.intent.action == .add ? "添加成员确认" : "移除成员确认")
                            if pending.work?.execution == .committed { Text("原操作已获服务器确认") }
                            else if pending.work?.execution == .closed { Text("服务器确认未执行") }
                            else if pending.work?.execution == .rejected || pending.work?.execution == .conflicted { Text("未获准执行，请刷新成员状态") }
                            else if pending.work?.scheduling == .needsAttention {
                                Text("原操作结果待确认")
                                Button("重试") { Task { await store.groupManagement.continueMembership(pending) } }
                            } else if pending.confirmationRequired {
                                Text("成员状态已变化，请重新确认")
                                Button("重新确认") { Task { await store.groupManagement.continueMembership(pending) } }
                            } else { Text(pending.work==nil ? "正在准备操作" : "正在处理") }
                            if pending.work==nil { Button("取消确认") { Task { await store.groupManagement.discardMembership(pending) } } }
                        }.font(.caption).padding(.horizontal)
                    }
                    ForEach(store.groupManagement.memberAdministrationPending,id:\.id) { pending in
                        HStack {
                            Text(pending.intent.action == .remove ? "成员移除" : "成员禁言")
                            if pending.work?.execution == .committed { Text("服务器已确认原操作结果") }
                            else if pending.work?.execution == .closed { Text("服务器确认未执行") }
                            else if pending.work?.execution == .rejected || pending.work?.execution == .conflicted { Text("未获准执行，请刷新成员状态") }
                            else if pending.work?.scheduling == .needsAttention {
                                Text("原操作结果待确认")
                                Button("重试") { Task { await store.groupManagement.continueMemberAdministration(pending) } }
                            } else if pending.confirmationRequired {
                                Text("确认窗口已结束或权限需重新核对")
                                Button("重新确认") { Task { await store.groupManagement.continueMemberAdministration(pending) } }
                            } else { Text(pending.work == nil ? "正在准备操作" : "正在处理") }
                            if pending.work==nil { Button("取消确认") { Task { await store.groupManagement.discardMemberAdministration(pending) } } }
                        }.font(.caption).padding(.horizontal)
                    }
                    ForEach(store.groupManagement.messageRemovalPending, id: \.work.id) { pending in
                        VStack(alignment: .leading) {
                            Text(store.groupManagement.messageRemovalStatus(pending)).font(.footnote)
                            if pending.work.scheduling == .needsAttention {
                                Button("继续核对原移除") { Task { await store.groupManagement.resumeMessageRemoval(pending.work.id) } }
                            }
                        }
                    }
                    ForEach(store.forwardPlans,id:\.work.id) { plan in
                        HStack {
                            Text("转发：\(plan.succeeded) 已接受，\(plan.rejected) 拒绝，\(plan.cancelled) 未启动取消，\(plan.unresolved) 待确认")
                            if plan.work.scheduling == .needsAttention {
                                Button("继续确认") { Task { await store.resumeForwardPlan(plan.work.id) } }
                            }
                            if !plan.work.execution.isTerminal && !plan.cancellationRequested {
                                Button("停止剩余") { Task { await store.cancelRemainingForwardPlan(plan.work.id) } }
                            }
                        }.font(.caption).padding(.horizontal).disabled(store.changingForwardPlanID != nil)
                    }
                    if let feedback=store.forwardSyncFeedback { Text(feedback).font(.caption).padding(.horizontal) }
                    ForEach(store.messageMutations, id:\.work.id) { snapshot in
                        if snapshot.work.scheduling == .needsAttention {
                            HStack {
                                Text("消息修改结果仍待确认，原操作已保留。")
                                    .font(.footnote)
                                Button("继续确认") { Task { await store.resumeMessageMutation(snapshot.work.id) } }
                                    .disabled(store.resumingMutationID != nil)
                                    .accessibilityIdentifier("im.messageMutation.resume.\(snapshot.work.id.uuidString)")
                            }.padding()
                        } else if snapshot.work.execution == .conflicted {
                            Text("消息已被更新，修改草稿已保留。请刷新当前消息后重新编辑。")
                                .font(.footnote).padding()
                        } else if snapshot.work.execution == .expiredUnsubmitted {
                            Text("消息修改尚未提交且已超过确认期限，请重新检查当前消息。")
                                .font(.footnote).padding()
                        }
                    }
                    if let feedback=store.mutationSyncFeedback {
                        Text(feedback).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }

                    if store.isGroupConversation, let announcement = store.groupManagement.groupAnnouncement, !announcement.body.isEmpty {
                        GroupAnnouncementBanner(announcement: announcement) {
                            presentedDetailSheet = .groupAnnouncement
                        }
                    }
                    conversationTimeline
                }
            }
        }
        .pageSurface()
        #if os(macOS)
        .navigationTitle(store.presentationKey != nil || store.isGroupConversation ? "" : "会话")
        #else
        .navigationTitle(store.isGroupConversation ? store.title : "会话")
        #endif
        .platformInlineNavigationTitle()
        .toolbar {
            if let key = store.presentationKey {
                ToolbarItem(placement: .principal) {
                    Button { userContext?.navigation.push(ConversationDetailDestination.profile(key)) } label: {
                        ProfilePresentationView(key: key, size: 32) { profile in
                            HStack(spacing: 8) {
                                ProfileAvatar(user: profile, size: 32)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(profile.name ?? "用户").font(.headline).lineLimit(1)
                                    headerActivity
                                }
                            }
                        }
                    }.buttonStyle(.plain).accessibilityLabel("查看对方资料").accessibilityValue(headerActivityText ?? "").accessibilityIdentifier("im.chat.peer-profile")
                }
                .duoHorizontalOnlyAxis()
            } else if store.isGroupConversation, let room = try? RoomID(store.roomID) {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        AuthorizedGroupAvatarView(roomID: room, size: 32, fallbackTitle: store.title)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(store.title).font(.headline).lineLimit(1)
                            headerActivity
                        }
                    }
                }
                .duoHorizontalOnlyAxis()
            }
        }
        .platformInlineNavigationTitle()
        .toolbar { conversationToolbar }
        .sheet(item: presentedSheetBinding) { presented in
            Group {
                switch presented {
                case .detail(let sheet):
                    switch sheet {
                    case .groupReadReceipts(let message):
                        GroupReadReceiptsSheet(store: store.groupReadReceipts, message: message)
                    case .edit(let message):
                        MessageEditSheet(store: store, message: message)
                    case .forward:
                        ForwardMessagesSheet(store: store)
                    case .groupAnnouncement:
                        GroupAnnouncementSheet(store: store.groupManagement)
                    }
                case .groupCapability(let proposal):
                    NavigationStack(path: $groupCapabilityPath) {
                        Form {
                            Section("重新确认群操作") {
                                Text(groupCapabilityTitle(proposal.action))
                                switch proposal.action {
                                case .pin(_,let desired,_): Text(desired ? "将这条消息置顶" : "取消这条消息的置顶")
                                case .announcement(let body,_): Text(body)
                                case .rolePermissions(let role,let permissions,_):
                                    Text(role == .admin ? "角色：管理员" : "角色：普通成员")
                                    Text(permissions.isEmpty ? "不授予上述群权限" : permissions.map(\.title).sorted().joined(separator:"、"))
                                case .transferOwnership(let target,_):
                                    Text("转让群主后，你将成为普通成员。接任成员：")
                                    if let key = store.groupManagement.groupPresentationKey(for: target) { AuthorizedProfileNameView(key: key) }
                                case .dissolve: Text("所有成员都将退出群聊，解散后无法恢复。")
                                case .memberRole(_,let role,_): Text(role == .admin ? "将原目标成员设为管理员" : "将原目标成员设为普通成员")
                                }
                                Text("请确认操作内容，提交后将在后台处理。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Button("确认提交") { Task { await store.groupManagement.confirmGroupCapability(proposal) } }
                                .buttonStyle(PrimaryButtonStyle())
                            Button("返回",role:.cancel) { store.groupManagement.groupCapabilityReconfirmation=nil }
                                .buttonStyle(PlatformListRowButtonStyle())
                        }
                        .groupedPageSurface()
                        .navigationTitle("确认群操作")
                    }
                }
            }
            .platformSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 460, idealHeight: 560)
        }
        .task(id: store.presentationKey) {
            guard let key = store.presentationKey else { return }
            peerActions = userContext?.contacts.profileActions(for: key.userID)
            await peerActions?.run()
        }
        .fileImporter(
            isPresented: $isPresentingAttachmentImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { await store.composer.stageAttachment(from: url) }
        }
        .confirmationDialog("发送原文件可能包含拍摄地点等原始信息", isPresented: $confirmOriginalPhotos, titleVisibility: .visible) {
            Button("选择原文件") { isPresentingPhotoPicker = true }
            Button("取消", role: .cancel) {}
        }
        .photoAndVideoLibraryPicker(isPresented: $isPresentingPhotoPicker,
                                    maximumSelectionCount: photoSelectionLimit, original: originalPhotos, batch: photoBatch) { media in
            await stageSelectedMedia(media)
        }
        .chatCameraPicker(isPresented: $isPresentingCamera, isImporting: $isImportingPhotos) { media in
            await stageSelectedMedia(media)
        }
        .task { _ = await store.composer.restoreDraft() }
        .task { await store.observeProjectionChanges(skipInitialCatchUpGate: focusedMessageID != nil) }
        .task { await store.pollVisibleHybridGroupEvents() }
        .authorPresentationPage(context: store.authorPresentationContext)
        .task(id: store.composer.trackedSendIntentID) { await store.composer.observeSendConfirmation() }
        .task(id: store.composer.pendingResourceSendPage) { await store.observeResourceSends() }
        .task(id: store.composer.observesUploads) { await store.composer.observeUploadProgress() }
        .task { await store.observeReadSync() }
        .task {
            if let resourceLibrary { await store.observeDownloads(in: resourceLibrary.center) }
        }
        .onAppear {
            timelineIsPresented = true
            if let target = userContext?.navigation.takeSearchResult(for: store.roomID) {
                focusMessage(target)
            }
        }
        .task(id: readableMessage) {
            if let readableMessage {
                await store.reportVisibleMessage(readableMessage)
            } else {
                store.stopReportingVisibleMessages()
            }
        }
        .onDisappear {
            timelineIsPresented = false
            store.cancelInitialImagePreviews()
            store.stopReportingVisibleMessages()
            visibleMessage = nil
        }
        .task { await store.observeMessageMutations() }
        .task { await store.groupManagement.observeMessageRemoval() }
        .task {
            await store.groupManagement.loadGroupMembers()
            guard !Task.isCancelled else { return }
            await store.groupManagement.loadGroupRolePolicies()
        }
        .onDisappear { store.groupManagement.endMessageRemovalPage() }
        .task(id: store.groupManagement.messageRemovalProposal?.expires) {
            guard let expires = store.groupManagement.messageRemovalProposal?.expires else { return }
            do { try await Task.sleep(until: expires, clock: .continuous) }
            catch { return }
            if store.groupManagement.messageRemovalProposal?.expires == expires { store.groupManagement.messageRemovalProposal = nil }
        }
        .confirmationDialog(confirmationTitle,
                            isPresented: Binding(get: { activeConfirmation != nil }, set: { if !$0 {
                                store.groupManagement.messageRemovalProposal = nil
                                store.groupManagement.pendingPinBaseline = nil
                            } }), titleVisibility: .visible, presenting: activeConfirmation) { confirmation in
            switch confirmation {
            case .removeMessage(let proposal):
                Button("移除消息", role: .destructive) {
                    Task { await store.groupManagement.confirmMessageRemoval(proposal) }
                }
                Button("取消", role: .cancel) { store.groupManagement.messageRemovalProposal = nil }
            case .pin(let baseline):
                Button(baseline.isPinned ? "取消置顶" : "置顶") {
                    Task { await store.groupManagement.confirmPinInGroup(baseline) }
                }
                Button("取消", role: .cancel) { store.groupManagement.pendingPinBaseline = nil }
            }
        } message: { confirmation in
            if case .removeMessage = confirmation {
                Text("此操作将对所有成员移除消息。状态或权限变化时，服务器会拒绝原确认。")
            }
        }
        .task { await store.groupManagement.observeGroupCapabilities() }
        .task { await store.groupManagement.observeMembership() }
        .task { await store.groupManagement.observeMemberAdministration() }
        .task { await store.observeForwardPlans() }
        .task { await store.liveActivity.observe() }
        .task(id: focusedMessageID) {
            guard let focusedMessageID else { return }
            await store.loadTimeline(containing: focusedMessageID)
        }
        .onChange(of: initiallyFocusedMessageID) { _, next in
            guard let next else { return }
            focusMessage(next)
        }
        #if os(macOS)
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleMacAttachmentDrop(providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        Label("松开以添加为消息附件", systemImage: "arrow.down.doc.fill")
                            .font(.headline)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(16)
                    .allowsHitTesting(false)
            }
        }
        #endif
    }

    private func focusMessage(_ id: String) {
        if focusedMessageID == id {
            focusedMessageID = nil
            Task { @MainActor in focusedMessageID = id }
        } else {
            focusedMessageID = id
        }
    }

    private func groupCapabilityTitle(_ action:GroupCapabilityAction) -> String {
        switch action {
        case .pin: "消息置顶"
        case .announcement: "群公告"
        case .rolePermissions: "群权限"
        case .memberRole: "成员角色"
        case .transferOwnership: "群主转让"
        case .dissolve: "解散群聊"
        }
    }

    private var headerActivityText: String? {
        if !store.liveActivity.typingUserIDs.isEmpty {
            if store.isGroupConversation {
                return store.liveActivity.typingUserIDs.count == 1 ? "有人正在输入…" : "多位成员正在输入…"
            }
            return "对方正在输入…"
        }
        guard !store.isGroupConversation, let presence = store.liveActivity.peerPresence else { return nil }
        return presence.isOnline ? "在线" : "离线"
    }

    @ViewBuilder
    private var headerActivity: some View {
        if let text = headerActivityText {
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityLabel(store.isGroupConversation ? "会话状态" : "对方状态")
                .accessibilityValue(text)
                .accessibilityIdentifier(store.liveActivity.typingUserIDs.isEmpty ? "im.conversation.presence" : "im.conversation.typing")
        }
    }

    private var readableMessage: VisibleConversationMessage? {
        guard timelineIsPresented, scenePhase == .active, presentedSheetBinding.wrappedValue == nil,
              activeConfirmation == nil, !isPresentingAttachmentImporter,
              !isPresentingPhotoPicker, !isPresentingCamera, store.coveringMedia.isEmpty else { return nil }
        return visibleMessage
    }

    private var conversationTimeline: some View {
        // UIKit-hosted cells have their own SwiftUI environment.
        let navigation = userContext?.navigation
        return ChatTimelineScroll(
            snapshot: .init(timeline: store.timeline, pending: store.composer.pendingResourceSends,
                            revision: store.timelineRevision),
            roomID: store.roomID, visibleMessage: $visibleMessage,
            historical: store.isBrowsingHistoricalTimeline, focusedMessageID: $focusedMessageID,
            followsOwnSend: $followsOwnSend, latestRequest: latestScrollRequest,
            canLoadOlder: store.canLoadOlderTimeline && !store.isLoadingOlderTimeline && !store.isLoadingNewerTimeline && !store.isReturningToLatestTimeline,
            loadOlder: { await store.loadOlderTimeline() },
            canLoadNewer: store.canLoadNewerTimeline && !store.isLoadingNewerTimeline && !store.isLoadingOlderTimeline && !store.isReturningToLatestTimeline,
            loadNewer: { await store.loadNewerTimeline() }
        ) {
            VStack(spacing: 8) {
                if store.composer.pendingResourceSendPage > 0 {
                    Button("较新的待处理发送") { store.composer.previousPendingResourceSendPage() }
                }
                if store.composer.hasNextPendingResourceSendPage {
                    Button("查看更多待处理发送") { store.composer.nextPendingResourceSendPage() }
                }
                if store.isHistoryIncomplete {
                    Label("更早的消息已不可用", systemImage: "clock.badge.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .accessibilityLabel("更早的消息已不可用")
                        .accessibilityIdentifier("im.message.history-incomplete")
                }
                if store.isLoadingOlderTimeline {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .accessibilityLabel("正在加载更早消息")
                        .accessibilityIdentifier("im.message.loading-older")
                } else if store.canLoadOlderTimeline {
                    Button(store.olderTimelineLoadFailed ? "加载更早消息失败，轻点重试" : "加载更早消息") {
                        Task { await store.loadOlderTimeline() }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .disabled(store.isReturningToLatestTimeline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .accessibilityIdentifier("im.message.load-older")
                }
            }.padding(.horizontal, 16)
        } row: { item in
            Group {
                switch item {
                case .committed(.message(let message, _)):
                    ConversationMessageRow(
                        store: store,
                        message: message,
                        showProfile: { navigation?.push(ConversationDetailDestination.profile($0)) },
                        beginEditing: { presentedDetailSheet = .edit(message) },
                        showReadReceipts: { presentedDetailSheet = .groupReadReceipts(message) },
                        beginForward: {
                            store.beginForwardSelection(with: message)
                            presentedDetailSheet = .forward
                        }
                    )
                case .committed(.activity(let activity)):
                    ConversationTimelineActivityRow(activity: activity)
                case .pending(let pending):
                    PendingMessageRow(pending: pending, avatarKey: store.ownAvatarKey,
                        retry: { Task { await store.composer.retryResourceSend(pending.id) } },
                        cancel: { Task { await store.composer.cancelResourceSend(pending.id) } },
                        rememberImage: store.rememberOutgoingPreview,
                        borrowImage: { try await store.composer.borrowPendingImage(jobID: $0) })
                        .environment(store)
                }
            }
            .padding(.horizontal, 12)
            .environment(\.accountResourceLibrary, resourceLibrary)
            .padding(.vertical, 8)
        } composer: {
            floatingComposer
        }
    }

    private var floatingComposer: some View {
        VStack(spacing: 0) {
            if store.initialCatchUpState == .catchingUpInBackground {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在同步最新消息…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 8)
                .accessibilityIdentifier("im.message.syncing-latest")
            } else if store.pendingNewMessagesBannerCount > 0 {
                Button {
                    Task {
                        await store.acknowledgePendingNewMessages()
                        focusedMessageID = nil
                        latestScrollRequest &+= 1
                    }
                } label: {
                    Label("\(store.pendingNewMessagesBannerCount) 条新消息", systemImage: "arrow.down")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .padding(.bottom, 8)
                .accessibilityIdentifier("im.message.jump-new-messages")
            }

            if store.isBrowsingHistoricalTimeline && (!store.timeline.isEmpty || !store.composer.pendingResourceSends.isEmpty) {
                Button {
                    Task {
                        await store.returnToLatestTimeline()
                        if !store.isBrowsingHistoricalTimeline {
                            focusedMessageID = nil
                            latestScrollRequest &+= 1
                        }
                    }
                } label: {
                    if store.isReturningToLatestTimeline {
                        ProgressView("正在返回最新消息…")
                    } else {
                        Label("返回最新消息", systemImage: "arrow.down.to.line")
                    }
                }
                .disabled(store.isLoadingOlderTimeline || store.isReturningToLatestTimeline)
                .frame(maxWidth: .infinity)
                .accessibilityHint("重新加载当前会话的最新消息")
                .accessibilityIdentifier("im.message.return-latest")
            }

            if !store.isGroupConversation, store.composer.canSendInDirectConversation == false || store.directAccountKind == .system {
                Text(store.directAccountKind == .system ? "此系统账号仅用于发送通知" : "当前无法向此会话发送消息")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("im.message.sending-restricted")
            }
            if let feedback = store.composer.availabilityFeedback {
                Text(feedback).font(.footnote).foregroundStyle(.secondary)
                    .onAppear { announceAccessibilityAnnouncement(feedback) }
                    .onChange(of: feedback) { _, value in announceAccessibilityAnnouncement(value) }
                    .accessibilityIdentifier("im.message.availability-feedback")
            }
            if let sendFeedback = store.composer.sendFeedback {
                Text(sendFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .onAppear { announceAccessibilityAnnouncement(sendFeedback) }
                    .onChange(of: sendFeedback) { _, updatedFeedback in
                        announceAccessibilityAnnouncement(updatedFeedback)
                    }
                    .accessibilityIdentifier("im.message.send-feedback")
            }
            if let messageActionFeedback = store.messageActionFeedback {
                Text(messageActionFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .onAppear { announceAccessibilityAnnouncement(messageActionFeedback) }
                    .onChange(of: messageActionFeedback) { _, updatedFeedback in
                        announceAccessibilityAnnouncement(updatedFeedback)
                    }
                    .accessibilityIdentifier("im.message.action-feedback")
            }
            if let feedback = store.groupManagement.feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .onAppear { announceAccessibilityAnnouncement(feedback) }
                    .onChange(of: feedback) { _, value in announceAccessibilityAnnouncement(value) }
                    .accessibilityIdentifier("im.group.action-feedback")
            }
            messageComposer
        }
    }

    private var messageComposer: some View {
        @Bindable var composer = store.composer
        return MessageComposerPanel {
            if !composer.attachments.isEmpty || !photoBatch.entries.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(composer.attachments) { attachment in
                            ConversationAttachmentRow(store: composer, attachment: attachment)
                                .frame(width: 240)
                                .padding(8)
                                .background(VisualStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                        }
                        ForEach(photoBatch.entries) { entry in
                            ChatPhotoPreparationRow(batch: photoBatch, entry: entry)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("im.message.attachments")
            }
            if store.isGroupConversation && (showsMentionInput || !composer.mentionHandlesText.isEmpty) {
                ComposerTextInput(
                    text: $composer.mentionHandlesText,
                    placeholder: "提及（@all 或 @handle）",
                    accessibilityLabel: "提及成员",
                    accessibilityHint: "输入 @all 或成员公开 ID，用逗号或换行分隔；最多 20 个"
                )
                .platformAutocapitalizationDisabled()
                .autocorrectionDisabled()
                .disabled(composer.isSending || composer.canSendInDirectConversation == false)
                .accessibilityIdentifier("im.message.mentions")
            }
            if let replyTarget = composer.replyTarget {
                HStack(spacing: 8) {
                    Image(systemName: "arrowshape.turn.up.left.fill")
                    Text("回复：\(replyTarget.text.isEmpty ? "附件" : replyTarget.text)")
                        .lineLimit(1)
                    Spacer()
                    Button("取消") { composer.cancelReply() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("im.message.reply.cancel")
                }
                .font(.subheadline)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("im.message.reply.composer")
            }
            MessageComposerBar(
                sendState: composer.isSending ? .saving : (canSendDraft ? .ready : .unavailable),
                sendIdentifier: "im.message.send",
                onSend: sendFromComposer
            ) {
                composerOptions
                ComposerTextInput(
                    text: $composer.draft,
                    placeholder: "发送消息…",
                    accessibilityLabel: "消息内容",
                    accessibilityHint: "输入要发送的消息",
                    onSubmit: {
                        if canSendDraft { sendFromComposer() }
                    }
                )
                .disabled(composer.canSendInDirectConversation == false || store.directAccountKind == .system)
                .onChange(of: composer.draft) { _, draft in store.liveActivity.updateTyping(for: draft) }
                #if os(macOS)
                .onKeyPress(characters: CharacterSet(charactersIn: "vV")) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    return handleMacClipboardImagePaste() ? .handled : .ignored
                }
                #endif
                .accessibilityIdentifier("im.message.draft")
            }
        }
    }

    private var composerOptions: some View {
        ComposerOptionsButton(
            display: .init(
                canAttach: store.composer.canAddAttachment && store.directAccountKind != .system && !isImportingPhotos && photoBatch.entries.isEmpty,
                isImporting: isImportingPhotos || photoBatch.next != nil,
                mentionsTitle: store.isGroupConversation ? (showsMentionInput ? "收起提及" : "提及成员") : nil
            )
        ) { action in
            switch action {
            case .photos, .originalPhotos:
                photoSelectionLimit = MessageCommandLimits.maxMediaAttachments - store.composer.attachments.count
                originalPhotos = action == .originalPhotos
                if originalPhotos { confirmOriginalPhotos = true }
                else { isPresentingPhotoPicker = true }
            case .camera:
                isPresentingCamera = true
            case .file:
                isPresentingAttachmentImporter = true
            case .mentions:
                showsMentionInput.toggle()
            }
        }
        .frame(width: 44, height: 44)
    }

    #if os(macOS)
    private func handleMacAttachmentDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !isImportingPhotos, store.composer.canAddAttachment, store.directAccountKind != .system else { return false }
        let items = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        guard !items.isEmpty else { return false }
        isImportingPhotos = true
        Task { @MainActor [composer = store.composer] in
            defer { isImportingPhotos = false }
            // 草稿一次只接收一个导入任务，按拖入顺序逐个完成暂存。
            for provider in items {
                guard !Task.isCancelled, composer.canAddAttachment else { break }
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    let data: Data? = await withCheckedContinuation { continuation in
                        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                            continuation.resume(returning: data)
                        }
                    }
                    guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { continue }
                    await composer.stageAttachment(from: url)
                } else {
                    let image: PhotoLibraryImage? = await withCheckedContinuation { continuation in
                        _ = provider.loadTransferable(type: PhotoLibraryImage.self) { result in
                            continuation.resume(returning: try? result.get())
                        }
                    }
                    if let image { await composer.stageAttachment(photo: image.content) }
                }
            }
        }
        return true
    }

    private func handleMacClipboardImagePaste() -> Bool {
        guard !isImportingPhotos, store.composer.canAddAttachment, store.directAccountKind != .system else { return false }
        let pasteboard = NSPasteboard.general
        // 若剪贴板含纯文本，交给系统输入框执行常规文本粘贴，不拦截。
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return false
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let first = urls.first {
            Task { @MainActor in
                await store.composer.stageAttachment(from: first)
            }
            return true
        }
        if let image = NSImage(pasteboard: pasteboard),
           let normalized = Self.normalizeMacPastedImage(image) {
            Task { @MainActor in
                await store.composer.stageAttachment(photo: normalized)
            }
            return true
        }
        return false
    }

    private static func normalizeMacPastedImage(_ image: NSImage) -> NormalizedPhoto? {
        guard let cgImage = image.cgImageCompat,
              let data = image.jpegDataCompat(compressionQuality: 0.86),
              !data.isEmpty else { return nil }
        let dims = try? LocalResourceImageDimensions(width: cgImage.width, height: cgImage.height)
        return NormalizedPhoto(data: data, format: .jpeg, imageDimensions: dims)
    }
    #endif

    @discardableResult
    private func stageSelectedMedia(_ media: PhotoLibraryMediaItem) async -> Bool {
        switch media {
        case .photo(let photo):
            await store.composer.stageAttachment(photo: photo)
        case .original(let photo):
            await store.composer.stageAttachment(from: photo.url)
        case .video(let video):
            await store.composer.stageAttachment(from: video.temporaryFileURL)
        }
    }

    private func sendFromComposer() {
        focusedMessageID = nil
        followsOwnSend = true
        Task {
            await store.sendDraft()
            if !store.composer.draft.isEmpty { followsOwnSend = false }
        }
    }

    private var canSendDraft: Bool {
        !store.composer.isSending
            && store.composer.attachmentImportsInFlight == 0
            && !isImportingPhotos && photoBatch.entries.isEmpty
            && store.directAccountKind != .system
            && store.composer.canSendInDirectConversation != false
            && (!store.composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.composer.attachments.isEmpty)
    }

    @ToolbarContentBuilder
    private var conversationToolbar: some ToolbarContent {
        if store.isSelectingMessagesForForward {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { store.endForwardSelection() }
                    .accessibilityIdentifier("im.message.forward.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("转发 \(store.selectedForwardCount)") { presentedDetailSheet = .forward }
                    .disabled(store.selectedForwardCount == 0)
                    .accessibilityIdentifier("im.message.forward.selected")
            }
        } else {
            ToolbarItem(placement: .platformTopBarTrailing) {
                if let navigation = userContext?.navigation {
                    Button {
                        navigation.showSettings(for: store)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("会话设置")
                    .accessibilityIdentifier("im.conversation.detail.tools")
                } else {
                    NavigationLink(value: ConversationDetailDestination.settings(roomID: store.roomID)) { Image(systemName: "ellipsis") }
                        .accessibilityLabel("会话设置")
                        .accessibilityIdentifier("im.conversation.detail.tools")
                }
            }
            .duoVerticalPreferredAxis()
        }
    }
}
