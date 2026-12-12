import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

struct ConversationListView: View {
    @State private var newDirectPath = NavigationPath()

    @State private var messageSearchPath = NavigationPath()

    private enum PresentedSheet: String, Identifiable {
        case newDirect
        case newGroup
        case messageSearch
        case favorites

        var id: String { rawValue }
    }

    @Environment(\.userInteractionContext) private var userContext
    @Bindable var store: ConversationListStore
    let localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture?
    private let accountMenu: ConversationAccountMenu?
    private let rootNavigation: RootNavigationStore
    @State private var presentedSheet: PresentedSheet?
    @State private var conversationAfterSheetDismissal: ConversationDestination?
    @State private var directTargetUserID: String
    @State private var groupTitle = ""
    @State private var groupMemberUserIDs = ""
    @State private var directSubmissionTask: Task<Void, Never>?
    @State private var messageSearchStore: ConversationSearchStore?
    @State private var ownedConversationQuery = ""
    @State private var ownedIsSearchPresented = false
    private let externalConversationQuery: Binding<String>?
    private let externalIsSearchPresented: Binding<Bool>?

    init(
        store: ConversationListStore,
        localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture? = nil,
        accountMenu: ConversationAccountMenu? = nil,
        rootNavigation: RootNavigationStore? = nil,
        conversationQuery: Binding<String>? = nil,
        isSearchPresented: Binding<Bool>? = nil
    ) {
        self.store = store
        self.localE2EConversationLaunchFixture = localE2EConversationLaunchFixture
        self.accountMenu = accountMenu
        self.rootNavigation = rootNavigation ?? RootNavigationStore()
        self.externalConversationQuery = conversationQuery
        self.externalIsSearchPresented = isSearchPresented
        _directTargetUserID = State(
            initialValue: localE2EConversationLaunchFixture?.directTargetHandle ?? ""
        )
        _groupTitle = State(
            initialValue: localE2EConversationLaunchFixture?.initialGroupTitle ?? ""
        )
        _groupMemberUserIDs = State(
            initialValue: localE2EConversationLaunchFixture?.initialGroupMemberHandles ?? ""
        )
    }

    private var queryBinding: Binding<String> {
        externalConversationQuery ?? $ownedConversationQuery
    }

    private var searchPresentedBinding: Binding<Bool> {
        externalIsSearchPresented ?? $ownedIsSearchPresented
    }

    private var activeConversationQuery: String {
        queryBinding.wrappedValue
    }

    private var trimmedConversationQuery: String {
        activeConversationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let hasQuery = !trimmedConversationQuery.isEmpty
        let isSearchPresented = searchPresentedBinding.wrappedValue
        let isSearchActive = isSearchPresented || hasQuery
        Group {
            Group {
                switch store.state {
                case .loading:
                    ProgressView("正在加载会话…")
                case .failed:
                    VStack(spacing: 12) {
                        ContentUnavailableView("无法读取本地会话", systemImage: "exclamationmark.triangle")
                        Button("重试") { Task { await store.refresh() } }
                    }
                case .loaded:
                    VStack(spacing: 0) {
                        InlineSearchBar(
                            text: queryBinding,
                            isActive: searchPresentedBinding,
                            prompt: "搜索会话或聊天记录",
                            identifier: "im.conversation.search"
                        )
                        ConversationSnapshotList(store: store, query: "", navigation: rootNavigation)
                            .id(ObjectIdentifier(store))
                            .opacity(isSearchActive ? 0 : 1)
                            .allowsHitTesting(!isSearchActive)
                            .accessibilityHidden(isSearchActive)
                            .overlay {
                                if hasQuery {
                                    ConversationUnifiedSearchView(
                                        store: store,
                                        query: trimmedConversationQuery,
                                        navigation: rootNavigation
                                    )
                                } else if isSearchPresented {
                                    ContentUnavailableView(
                                        "搜索会话或聊天记录",
                                        systemImage: "magnifyingglass",
                                        description: Text("输入昵称、群名称或聊天内容关键词")
                                    )
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .pageSurface()
                                }
                            }
                    }
                }
            }
            .navigationTitle(store.isShowingArchived ? "隐藏的聊天" : "消息")
            .platformInlineNavigationTitle()
            .pageSurface()
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 4) {
                if let feedback = store.conversationRefreshFeedback {
                    Text(feedback).font(.footnote).foregroundStyle(.secondary).padding(.horizontal).padding(.vertical, 6).accessibilityIdentifier("im.conversation.refresh-feedback")
                }
                if let feedback = store.conversationStateFeedback {
                    Text(feedback).font(.footnote).foregroundStyle(.secondary).padding(.horizontal).padding(.vertical, 6).accessibilityIdentifier("im.conversation.state-feedback")
                }
                }
            }
            .onChange(of: rootNavigation.conversationAction) { _, _ in
                guard let action = rootNavigation.consumeConversationAction() else { return }
                switch action {
                case .newDirect: presentedSheet = .newDirect
                case .newGroup: presentedSheet = .newGroup
                case .search:
                    messageSearchStore = store.messageSearchStore()
                    presentedSheet = messageSearchStore == nil ? nil : .messageSearch
                case .favorites: presentedSheet = .favorites
                }
            }
            .task { await store.observeDirectConversationRequests() }
            .task { await store.observeProjectionChanges() }
            .sheet(item: $presentedSheet, onDismiss: {
                openConversationAfterSheetDismissal()
                messageSearchStore = nil
            }) { sheet in
                Group {
                    switch sheet {
                    case .favorites:
                        FavoriteMessagesSheet(store: store)
                    case .messageSearch:
                        if let messageSearchStore {
                            NavigationStack(path: $messageSearchPath) {
                                MessageSearchView(store: messageSearchStore) { hit in
                                    conversationAfterSheetDismissal = .init(roomID: hit.roomID, messageID: hit.messageID)
                                    presentedSheet = nil
                                }
                            }
                        }
                    case .newDirect:
                        NavigationStack(path: $newDirectPath) {
                            Form {
                                Section("对方公开 ID") {
                                    TextField("@handle", text: $directTargetUserID)
                                        .platformAutocapitalizationDisabled()
                                        .autocorrectionDisabled()
                                        .disabled(store.isOpeningDirectConversation)
                                        .accessibilityIdentifier("im.conversation.direct-target")
                                }
                                if let feedback = store.directConversationFeedback {
                                    Text(feedback)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .groupedPageSurface()
                            .navigationTitle("新建私聊")
                            .platformInlineNavigationTitle()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("取消") { presentedSheet = nil }
                                        .accessibilityIdentifier("im.conversation.direct-cancel")
                                }
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("开始") {
                                        guard directSubmissionTask == nil else { return }
                                        let target = directTargetUserID
                                        directSubmissionTask = Task {
                                            if let destination = await store.openLocalFirstDirectConversation(handle: target), !Task.isCancelled {
                                                directSubmissionTask = nil
                                                directTargetUserID = ""
                                                if case .room(let route) = destination { rootNavigation.setFixtureRoom(route.roomID.rawValue) }
                                                conversationAfterSheetDismissal = destination
                                                presentedSheet = nil
                                            } else if !Task.isCancelled {
                                                directSubmissionTask = nil
                                            }
                                        }
                                    }
                                    .disabled(
                                        directTargetUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                            || store.isOpeningDirectConversation
                                    )
                                    .accessibilityIdentifier("im.conversation.direct-submit")
                                }
                            }
                            .onDisappear {
                                directSubmissionTask?.cancel()
                                directSubmissionTask = nil
                            }
                        }
                    case .newGroup:
                        GroupCreationSheet(store: store, groupTitle: $groupTitle, groupMemberUserIDs: $groupMemberUserIDs) { roomID in
                            rootNavigation.setFixtureRoom(roomID)
                            if let id = try? RoomID(roomID) { conversationAfterSheetDismissal = .init(roomID: id) }
                            presentedSheet = nil
                        }
                    }
                }
                .platformSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 420, idealHeight: 540)
            }
        }
    }

    private func openConversationAfterSheetDismissal() {
        guard let route = conversationAfterSheetDismissal else { return }
        conversationAfterSheetDismissal = nil
        rootNavigation.showConversation(route)
    }
}
