import Combine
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

    var body: some View {
        ConversationRoomPage(dependencies: dependencies, route: route)
            .id(route.roomID)
    }
}

private struct ConversationRoomPage: View {
    // StateObject 的延迟初始化让每个导航实例只创建一次详情，首轮布局就有标题和工具栏。
    @MainActor private final class Owner: ObservableObject {
        let store: ConversationDetailStore

        init(_ dependencies: ConversationNavigationDependencies, roomID: String) {
            let fixture = dependencies.fixtureRoomID == roomID
            store = dependencies.conversationStore.detailStore(
                for: roomID,
                initialDraft: fixture ? dependencies.fixtureInitialMessage : nil,
                initialMentionHandles: fixture ? dependencies.fixtureInitialMentionHandles : nil
            )
        }
    }

    let dependencies: ConversationNavigationDependencies
    let route: ConversationRoute
    @StateObject private var owner: Owner
    @State private var activeVisibility: UUID?

    init(dependencies: ConversationNavigationDependencies, route: ConversationRoute) {
        self.dependencies = dependencies
        self.route = route
        _owner = StateObject(wrappedValue: Owner(dependencies, roomID: route.roomID.rawValue))
    }

    var body: some View {
        ConversationDetailView(store: owner.store, initiallyFocusedMessageID: route.messageID?.rawValue)
            .onAppear {
                guard activeVisibility == nil else { return }
                let token = UUID()
                activeVisibility = token
                dependencies.onConversationAppear?(route.roomID, token)
            }
            .onDisappear {
                guard let token = activeVisibility else { return }
                dependencies.conversationStore.cancelEntryImages(in: route.roomID)
                activeVisibility = nil
                dependencies.onConversationDisappear?(token)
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
