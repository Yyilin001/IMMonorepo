import Foundation
import IMClientKit
import IMCore
import SwiftUI

/// Dependencies and destinations for the authenticated conversation stack.
/// Both the app root stack and a standalone profile stack install the same
/// registrations so a route behaves identically wherever it is opened.
struct ConversationNavigationDependencies {
    let conversationStore: ConversationListStore
    let groupInvitationStore: GroupInvitationStore?
    var navigation: RootNavigationStore? = nil
    var fixtureRoomID: String? = nil
    var fixtureInitialMessage: String? = nil
    var fixtureInitialMentionHandles: String? = nil
    var onConversationAppear: (@MainActor (RoomID, UUID) -> Void)? = nil
    var onConversationDisappear: (@MainActor (UUID) -> Void)? = nil
}

struct HostedConversationDetailView: View {
    let dependencies: ConversationNavigationDependencies
    let route: ConversationRoute
    @State private var activeVisibility: (roomID: RoomID, token: UUID)?
    @State private var store: ConversationDetailStore?

    var body: some View {
        Group {
            if let store {
                ConversationDetailView(
                    store: store,
                    initiallyFocusedMessageID: route.messageID?.rawValue)
                    .id(store.roomID)
            } else {
                ProgressView("正在加载消息…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .pageSurface()
            }
        }
        .task(id: route.roomID) {
            if let previous = activeVisibility, previous.roomID != route.roomID {
                dependencies.conversationStore.cancelEntryImages(in: previous.roomID)
                dependencies.onConversationDisappear?(previous.token)
                activeVisibility = nil
            }
            if activeVisibility == nil {
                let token = UUID()
                activeVisibility = (route.roomID, token)
                dependencies.onConversationAppear?(route.roomID, token)
            }
            if store?.roomID != route.roomID.rawValue {
                store = dependencies.conversationStore.detailStore(
                    for: route.roomID.rawValue,
                    initialDraft: dependencies.fixtureRoomID == route.roomID.rawValue ? dependencies.fixtureInitialMessage : nil,
                    initialMentionHandles: dependencies.fixtureRoomID == route.roomID.rawValue ? dependencies.fixtureInitialMentionHandles : nil
                )
            }
        }
        .onDisappear {
            if let active = activeVisibility {
                dependencies.conversationStore.cancelEntryImages(in: active.roomID)
                dependencies.onConversationDisappear?(active.token)
                activeVisibility = nil
            }
        }
    }
}

struct HostedLocalDirectConversationView: View {
    let dependencies: ConversationNavigationDependencies
    let operationID: UUID
    let service: DirectConversationService
    @State private var store: LocalDirectConversationStore?

    var body: some View {
        Group {
            if let store {
                LocalDirectConversationView(
                    store: store,
                    conversations: dependencies.conversationStore
                )
                .id(store.operationID)
            } else {
                ProgressView("正在连接…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .pageSurface()
            }
        }
        .task(id: operationID) {
            if store?.operationID != operationID {
                store = dependencies.conversationStore.localDirectConversationStore(
                    operationID: operationID,
                    service: service
                )
            }
        }
    }
}

struct HostedConversationRoomMessageSearchView: View {
    let dependencies: ConversationNavigationDependencies
    let route: ConversationMessageSearchRoute
    @Environment(\.userInteractionContext) private var userContext
    @State private var loadedRoute: ConversationMessageSearchRoute?
    @State private var searchStore: ConversationSearchStore?

    var body: some View {
        Group {
            if let searchStore {
                ConversationRoomMessageSearchView(
                    searchStore: searchStore,
                    conversationStore: dependencies.conversationStore,
                    roomID: route.roomID
                ) { hit in
                    dependencies.conversationStore.prefetchRoomOnEntry(roomID: hit.roomID.rawValue, focusedMessageID: hit.messageID)
                    let nav = dependencies.navigation ?? userContext?.navigation
                    nav?.pushConversation(.init(roomID: hit.roomID, messageID: hit.messageID))
                }
                .id(route)
            } else {
                ContentUnavailableView("暂不支持消息搜索", systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .pageSurface()
            }
        }
        .task(id: route) {
            if loadedRoute != route || searchStore == nil,
               let created = dependencies.conversationStore.messageSearchStore(scope: .room(route.roomID))
            {
                created.query = route.initialQuery
                loadedRoute = route
                searchStore = created
            }
        }
    }
}

/// Registered at the stack root, including while the chat itself is still loading.
private struct ConversationSecondaryPage<Content: View>: View {
    let dependencies: ConversationNavigationDependencies
    let roomID: String
    @ViewBuilder let page: (ConversationDetailStore, RootNavigationStore?) -> Content
    @Environment(\.userInteractionContext) private var context
    @State private var restoredStore: ConversationDetailStore?

    var body: some View {
        let navigation = dependencies.navigation ?? context?.navigation
        Group {
            if let store = navigation?.openRoom(roomID) ?? restoredStore {
                page(store, navigation)
            } else {
                ProgressView().task {
                    restoredStore = dependencies.conversationStore.detailStore(for: roomID)
                }
            }
        }
    }
}

private struct ConversationDestinations: ViewModifier {
    let dependencies: ConversationNavigationDependencies

    func body(content: Content) -> some View {
        content
            .navigationDestination(for: ConversationDetailDestination.self) { destination in
                switch destination {
                case .profile(let key):
                    UserProfileSheet(key: key, usesNavigationStack: false)
                case .settings(let roomID):
                    ConversationSecondaryPage(dependencies: dependencies, roomID: roomID) { store, _ in
                        ConversationSettingsView(store: store, groupInvitationStore: dependencies.groupInvitationStore)
                    }.id(destination)
                case .chatSearch(let roomID):
                    ConversationSecondaryPage(dependencies: dependencies, roomID: roomID) { store, navigation in
                        ConversationChatSearchView(detailStore: store) { hit in
                            navigation?.returnToMessage(hit.messageID.rawValue, in: roomID)
                        }
                    }.id(destination)
                }
            }
            .navigationDestination(for: ConversationRoute.self) { route in
                HostedConversationDetailView(dependencies: dependencies, route: route)
            }
            .navigationDestination(for: ConversationMessageSearchRoute.self) { route in
                HostedConversationRoomMessageSearchView(dependencies: dependencies, route: route)
            }
            .navigationDestination(for: LocalDirectConversationRoute.self) { route in
                if let service = dependencies.conversationStore.localDirectConversationService,
                   let operationID = route.operationID.uuidValue {
                    HostedLocalDirectConversationView(
                        dependencies: dependencies,
                        operationID: operationID,
                        service: service
                    )
                }
            }
    }
}

extension View {
    func conversationDestinations(_ dependencies: ConversationNavigationDependencies) -> some View {
        modifier(ConversationDestinations(dependencies: dependencies))
    }
}
