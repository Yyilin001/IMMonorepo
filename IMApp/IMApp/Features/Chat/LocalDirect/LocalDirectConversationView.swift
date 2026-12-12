import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

@MainActor @Observable
final class LocalDirectConversationStore {
    let operationID: UUID
    private let service: DirectConversationService
    private let conversations: ConversationListStore
    private(set) var detail: ConversationDetailStore?
    private(set) var publicIdentity: PublicIdentity?
    private(set) var request: DirectRoomPending?
    private(set) var messages: [LocalDirectMessage] = []
    private(set) var feedback: String?
    private(set) var isSaving = false
    private var hasLoadedMessages = false
    var draft = ""

    init(operationID: UUID, service: DirectConversationService, conversations: ConversationListStore) {
        self.operationID = operationID
        self.service = service
        self.conversations = conversations
        publicIdentity = conversations.localDirectIdentity(for: operationID)
    }
    convenience init(operationID: UUID, service: DirectRoomOperationService, conversations: ConversationListStore) {
        self.init(operationID: operationID, service: .init(service: service), conversations: conversations)
    }
    var roomID: String? {
        guard hasLoadedMessages, messages.isEmpty, case .opened(let room, _)? = request?.receipt?.outcome else { return nil }
        return room.rawValue
    }
    /// Retry the pending local send from the chat toolbar. The service stays
    /// behind this model intent instead of being reached from the View.
    func retryPreparingLocalMessages() async {
        do {
            try await service.prepareLocalMessages()
            feedback = nil
        } catch is CancellationError {
        } catch {
            feedback = "无法重试发送，请稍后重试。"
        }
    }

    func run() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.observeRequest() }
            group.addTask { await self.observeMessages() }
            await group.waitForAll()
        }
    }
    private func observeRequest() async {
        do {
            for try await requests in await service.updates() {
                try Task.checkCancellation()
                request = requests.first { $0.work.id == operationID }
                if let identity = request?.publicIdentity { publicIdentity = identity }
                resolveDetailIfReady()
            }
        } catch is CancellationError { }
        catch { feedback = "会话已保存在本机，暂时无法读取连接状态。" }
    }
    private func observeMessages() async {
        do {
            for try await values in await service.messageUpdates() {
                try Task.checkCancellation()
                messages = values.filter { $0.workID == operationID }
                hasLoadedMessages = true
                resolveDetailIfReady()
            }
        } catch is CancellationError { }
        catch { feedback = "暂时无法读取本地待发送消息。" }
    }
    private func resolveDetailIfReady() {
        guard !isSaving, detail == nil, let roomID, let identity = publicIdentity else { return }
        conversations.registerLocalDirectRoom(roomID, identity: identity)
        detail = conversations.detailStore(for: roomID, initialDraft: draft)
        draft = ""
    }
    func send() async {
        guard !isSaving else { return }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let reason = MessageCommandLimits.standard.messageLengthFeedback(for: trimmed) {
            feedback = reason
            return
        }
        isSaving = true
        defer {
            isSaving = false
            resolveDetailIfReady()
        }
        let text = draft
        do {
            try await service.enqueueLocalMessage(text: text, workID: operationID)
            if draft == text { draft = "" }
            feedback = nil
        } catch { feedback = "无法保存消息，输入内容已保留。" }
    }
}

struct LocalDirectConversationView: View {
    let store: LocalDirectConversationStore
    let conversations: ConversationListStore
    let groupInvitations: GroupInvitationStore?
    @Environment(\.userInteractionContext) private var context

    init(store: LocalDirectConversationStore, conversations: ConversationListStore,
         groupInvitations: GroupInvitationStore?) {
        self.store = store
        self.conversations = conversations
        self.groupInvitations = groupInvitations
    }

    var body: some View {
        @Bindable var store = store
        Group {
            if let detail = store.detail {
                ConversationDetailView(store: detail,
                    groupInvitationStore: groupInvitations)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 16) {
                            ForEach(store.messages) { message in
                                HStack {
                                    Spacer(minLength: 48)
                                    VStack(alignment: .trailing, spacing: 6) {
                                        Text(message.text).padding(14).foregroundStyle(.white)
                                            .background(VisualStyle.outgoing, in: RoundedRectangle(cornerRadius: 20))
                                        Text("等待会话连接后发送").font(.caption).foregroundStyle(.secondary)
                                    }
                                }.id(message.id)
                            }
                        }.padding(16)
                    }
                    .floatingComposerScrollEdge()
                    .defaultScrollAnchor(.bottom)
                    .platformScrollDismissesKeyboardInteractively()
                    .onChange(of: store.messages.last?.id) { _, id in
                        if let id {
                            proxy.scrollTo(id, anchor: .bottom)
                        }
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    MessageComposerPanel {
                        if let feedback = store.feedback { Text(feedback).font(.caption).foregroundStyle(.secondary) }
                        MessageComposerBar(
                            sendState: store.isSaving ? .saving : (store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .unavailable : .ready),
                            sendIdentifier: "im.local-direct.send",
                            onSend: { Task { await store.send() } }
                        ) {
                            ComposerTextInput(
                                text: $store.draft,
                                placeholder: "发送消息…",
                                accessibilityLabel: "消息内容",
                                accessibilityHint: "连接前发送的消息会保存在本机",
                                onSubmit: {
                                    guard !store.isSaving,
                                          !store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                                    Task { await store.send() }
                                }
                            )
                                .padding(.leading, 10)
                                .accessibilityIdentifier("im.local-direct.draft")
                        }
                    }
                }
                .navigationTitle(store.publicIdentity?.displayName ?? "聊天")
                .platformInlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 8) {
                            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.publicIdentity?.displayName ?? "聊天").font(.headline)
                                Text(store.request.map { ConversationListStore.directConversationRequestStatus($0) } ?? "正在连接")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    ToolbarItem(placement: .platformTopBarTrailing) {
                        if store.request?.receipt != nil, !store.messages.isEmpty {
                            Button("重试发送") { Task { await store.retryPreparingLocalMessages() } }
                        } else if let request = store.request, request.work.scheduling == .needsAttention {
                            Button("重试") { Task { await conversations.resumeDirectConversationRequest(request) } }
                        } else if let request = store.request, request.work.execution.isTerminal,
                                  let identity = request.publicIdentity {
                            Button("重试") {
                                Task {
                                    if let destination = await conversations.openLocalFirstDirectConversation(with: identity) {
                                        context?.navigation.showConversation(destination)
                                    }
                                }
                            }
                        }
                    }
                }
                .accessibilityIdentifier("im.local-direct.chat")
            }
        }
        .task { await store.run() }
    }
}


extension ConversationListStore {
    /// The destination owns the routed operation; the conversation store owns the
    /// shared list, cache and routing context used by the pending direct chat.
    func localDirectConversationStore(operationID: UUID, service: DirectConversationService) -> LocalDirectConversationStore {
        .init(operationID: operationID, service: service, conversations: self)
    }
}
