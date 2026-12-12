#if DEBUG
import Foundation
import IMClientKit
import IMCore
import SwiftUI

/// 在隔离的本地数据上运行实际的会话、联系人列表和搜索结果页。
struct PullSearchUITestView: View {
    @State private var navigation = RootNavigationStore()
    @State private var conversations: ConversationListStore
    @State private var contacts: ContactsStore

    init(fixture: AppLaunchConfiguration.PullSearchFixture) {
        let source = SearchDirectory(count: fixture == .populated ? 32 : 0)
        let user = UserID(uuid: UUID())
        _conversations = State(initialValue: ConversationListStore(environment: .init(
            userID: user.rawValue, projections: .init(dataSource: source, messageSearcher: source)
        )))
        _contacts = State(initialValue: ContactsStore(
            dataSource: source, identityResolver: source, socialOperations: source,
            directConversationOpener: source, currentUserID: user
        ))
    }

    var body: some View {
        NavigationStack(path: navigation.pathBinding) {
            TabView(selection: navigation.tabBinding) {
                ConversationListView(store: conversations, rootNavigation: navigation)
                    .tabItem { Label("消息", systemImage: "message") }
                    .tag(RootNavigationStore.Tab.conversations)
                ContactsRootView(store: contacts, rootNavigation: navigation)
                    .tabItem { Label("联系人", systemImage: "person.2") }
                    .tag(RootNavigationStore.Tab.contacts)
            }
            .navigationTitle(navigation.selectedTab == .conversations ? "消息" : "联系人")
            .platformInlineNavigationTitle()
            .conversationDestinations(.init(conversationStore: conversations, groupInvitationStore: nil, navigation: navigation))
        }
        .environment(\.userInteractionContext, .init(contacts: contacts, conversations: conversations, navigation: navigation))
        .task { await contacts.loadInitialLocalContent() }
    }
}

private struct SearchDirectory: ConversationDataSource, ContactsReading, PublicIdentityPresentationResolving,
    SocialOperationManaging, DirectConversationOpening, ConversationMessageSearching, GroupAnnouncementReading {
    let count: Int

    func conversationSummaryPage(for userID: String, isArchived: Bool, before cursor: ClientConversationListCursor?,
                                 limit: Int) async throws -> ConversationListPage {
        let items = (0..<count).map { index in
            ConversationListItem(id: "sample-\(index + 100)", title: "读书会 \(index + 100)", preview: "周末见",
                                 lastActivity: Date(timeIntervalSince1970: 1_780_000_000 - Double(index)),
                                 isOutgoing: false, kind: .group)
        }
        return .init(items: items, nextCursor: nil)
    }
    func timelinePage(in roomID: String, for userID: String, before cursor: ConversationTimelineCursor?,
                      limit: Int) async throws -> ConversationTimelinePage {
        let message = ConversationMessageItem(id: "weekend", revision: 1, text: "周末见",
            createdAt: .now, isOutgoing: false, isWithdrawn: false)
        return .init(items: [.message(message, timelineSequence: 1)], olderCursor: nil)
    }
    func groupAnnouncement(in roomID: String) async throws -> ClientGroupAnnouncement? {
        try .init(roomID: RoomID(roomID), body: "周六下午两点读书会", revision: 1, updatedAt: .now)
    }
    func searchMessages(_ request: MessageSearchRequest) async throws -> MessageSearchPage {
        .init(hits: [], nextCursor: nil)
    }
    func timelineWindow(in roomID: String, for userID: String, around messageID: String,
                        before: Int, after: Int) async throws -> ConversationTimelineLocation { .unavailable }
    func directory() async throws -> [ContactProjection] {
        try (0..<count).map { index in
            let id = try UserID("sample-\(index + 100)")
            let identity = try PublicIdentity(userID: id, handle: PublicHandle("friend_\(index + 100)"),
                                              displayName: "好友 \(index + 100)", accountKind: .regular)
            return ContactProjection(userID: id, state: .accepted, requestedByUserID: nil,
                                     updatedAt: .now, publicIdentity: identity)
        }
    }
    func socialProposals() async -> AsyncThrowingStream<[SocialOperationProposal], any Error> { .init { $0.finish() } }
    func socialUpdates() async -> AsyncThrowingStream<[SocialOperationPending], any Error> { .init { $0.finish() } }

    private enum Operation: Error { case unsupported }
    func hydrateRelationshipProfiles(for userIDs: [UserID]) async throws { throw Operation.unsupported }
    func resolveForPresentation(handle: String) async throws -> PublicIdentityLookupSnapshot { throw Operation.unsupported }
    func openConversation(with publicIdentity: PublicIdentity) async throws -> String { throw Operation.unsupported }
    func saveSocialProposal(action: SocialOperationAction, target: UserID) async throws -> UUID { throw Operation.unsupported }
    func confirmSocialProposal(id: UUID, snapshot: SocialOperationSnapshot) async throws { throw Operation.unsupported }
    func discardSocialProposal(id: UUID) async throws { throw Operation.unsupported }
    func socialBaseline(target: UserID) async throws -> SocialOperationSnapshot { throw Operation.unsupported }
    func enqueueSocial(action: SocialOperationAction, snapshot: SocialOperationSnapshot) async throws { throw Operation.unsupported }
    func resumeSocialConfirmation(workID: UUID) async throws { throw Operation.unsupported }
}
#endif
