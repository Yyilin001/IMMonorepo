import Foundation
import IMCore
import SwiftUI

/// Dependencies and destinations for the authenticated conversation stack.
/// Both the app root stack and a standalone profile stack install the same
/// registrations so a route behaves identically wherever it is opened.
struct ConversationNavigationDependencies {
    let conversationStore: ConversationListStore
    let groupInvitationStore: GroupInvitationStore?
    var fixtureRoomID: String? = nil
    var fixtureInitialMessage: String? = nil
    var fixtureInitialMentionHandles: String? = nil
    var onConversationAppear: (@MainActor (RoomID, UUID) -> Void)? = nil
    var onConversationDisappear: (@MainActor (UUID) -> Void)? = nil
}

private struct HostedConversationDetailView: View {
    let dependencies: ConversationNavigationDependencies
    let route: ConversationRoute
    @State private var visibilityToken = UUID()

    var body: some View {
        ConversationDetailView(
            store: dependencies.conversationStore.detailStore(
                for: route.roomID.rawValue,
                initialDraft: dependencies.fixtureRoomID == route.roomID.rawValue ? dependencies.fixtureInitialMessage : nil,
                initialMentionHandles: dependencies.fixtureRoomID == route.roomID.rawValue ? dependencies.fixtureInitialMentionHandles : nil),
            initiallyFocusedMessageID: route.messageID?.rawValue,
            groupInvitationStore: dependencies.groupInvitationStore)
        .onAppear {
            dependencies.onConversationAppear?(route.roomID, visibilityToken)
        }
        .onDisappear {
            dependencies.onConversationDisappear?(visibilityToken)
        }
    }
}

private struct ConversationDestinations: ViewModifier {
    let dependencies: ConversationNavigationDependencies

    func body(content: Content) -> some View {
        content
            .navigationDestination(for: ConversationRoute.self) { route in
                HostedConversationDetailView(dependencies: dependencies, route: route)
            }
            .navigationDestination(for: LocalDirectConversationRoute.self) { route in
                if let service = dependencies.conversationStore.localDirectConversationService,
                   let operationID = route.operationID.uuidValue {
                    LocalDirectConversationView(
                        store: dependencies.conversationStore.localDirectConversationStore(
                            operationID: operationID, service: service),
                        conversations: dependencies.conversationStore,
                        groupInvitations: dependencies.groupInvitationStore)
                }
            }
    }
}

extension View {
    func conversationDestinations(_ dependencies: ConversationNavigationDependencies) -> some View {
        modifier(ConversationDestinations(dependencies: dependencies))
    }
}
