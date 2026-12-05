import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit

struct ConversationListView: View {
    private enum NewConversationSheet: String, Identifiable {
        case direct
        case group

        var id: String { rawValue }
    }

    @Environment(\.userInteractionContext) private var userContext
    @Bindable var store: ConversationListStore
    let localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture?
    private let accountMenu: ConversationAccountMenu?
    private let rootNavigation: RootNavigationStore
    @State private var newConversationSheet: NewConversationSheet?
    @State private var conversationAfterSheetDismissal: ConversationDestination?
    @State private var directTargetUserID: String
    @State private var groupTitle = ""
    @State private var groupMemberUserIDs = ""
    @State private var directSubmissionTask: Task<Void, Never>?
    @State private var messageSearchStore: ConversationSearchStore?
    @State private var isPresentingMessageSearch = false
    @State private var isPresentingPreferenceActivity = false
    @State private var isPresentingFavorites = false
    @State private var conversationQuery = ""

    init(
        store: ConversationListStore,
        localE2EConversationLaunchFixture: LiveLocalAccountE2EConversationLaunchFixture? = nil,
        accountMenu: ConversationAccountMenu? = nil,
        rootNavigation: RootNavigationStore? = nil
    ) {
        self.store = store
        self.localE2EConversationLaunchFixture = localE2EConversationLaunchFixture
        self.accountMenu = accountMenu
        self.rootNavigation = rootNavigation ?? RootNavigationStore()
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

    var body: some View {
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
                    ConversationSnapshotList(store: store, query: conversationQuery, navigation: rootNavigation)
                        .id(ObjectIdentifier(store))
                }
            }
            .navigationTitle(store.isShowingArchived ? "隐藏的聊天" : "消息")
            .navigationBarTitleDisplayMode(.inline)
            .pageSurface()
            .safeAreaInset(edge: .top) {
                SearchField(title: "搜索会话", text: $conversationQuery,
                    identifier: "im.conversation.summary-search", clearLabel: "清除会话搜索")
            }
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
            .onChange(of: rootNavigation.conversationAction) { _, action in
                guard let action else { return }
                rootNavigation.conversationAction = nil
                switch action {
                case .newDirect: newConversationSheet = .direct
                case .newGroup: newConversationSheet = .group
                case .search:
                    messageSearchStore = store.messageSearchStore()
                    isPresentingMessageSearch = messageSearchStore != nil
                case .favorites: isPresentingFavorites = true
                case .preferences: isPresentingPreferenceActivity = true
                }
            }
            .sheet(isPresented: $isPresentingPreferenceActivity, onDismiss: openConversationAfterSheetDismissal) {
                if let activity = store.preferenceActivity {
                    PreferenceActivityView(store: activity, roomTitles: Dictionary(store.items.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })) { roomID in
                        conversationAfterSheetDismissal = .init(roomID: roomID)
                        isPresentingPreferenceActivity = false
                    }
                }
            }
            .sheet(isPresented: $isPresentingFavorites) { FavoriteMessagesSheet(store: store) }
            .task { await store.observeDirectConversationRequests() }
            .task { await store.observeProjectionChanges() }
            .sheet(isPresented: $isPresentingMessageSearch, onDismiss: {
                openConversationAfterSheetDismissal()
                messageSearchStore = nil
            }) {
                if let messageSearchStore {
                    NavigationStack {
                        MessageSearchView(store: messageSearchStore) { hit in
                            conversationAfterSheetDismissal = .init(roomID: hit.roomID.rawValue, messageID: hit.messageID.rawValue)
                            isPresentingMessageSearch = false
                        }
                    }
                }
            }
            .sheet(item: $newConversationSheet, onDismiss: openConversationAfterSheetDismissal) { sheet in
                switch sheet {
                case .direct:
                NavigationStack {
                    Form {
                        Section("对方公开 ID") {
                            TextField("@handle", text: $directTargetUserID)
                                .textInputAutocapitalization(.never)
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
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { newConversationSheet = nil }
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
                                        if case .room(let route) = destination { rootNavigation.fixtureRoomID = route.roomID }
                                        conversationAfterSheetDismissal = destination
                                        newConversationSheet = nil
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
                case .group:
                    GroupCreationSheet(store: store, groupTitle: $groupTitle, groupMemberUserIDs: $groupMemberUserIDs) { roomID in
                        rootNavigation.fixtureRoomID = roomID
                        conversationAfterSheetDismissal = .init(roomID: roomID)
                    }
                }
            }
        }
    }

    private func openConversationAfterSheetDismissal() {
        guard let route = conversationAfterSheetDismissal else { return }
        conversationAfterSheetDismissal = nil
        rootNavigation.showConversation(route)
    }
}
