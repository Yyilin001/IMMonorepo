import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit

struct AddFriendView: View {
    @Bindable var store: ContactsStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var actionTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section("公开 ID") {
                Button("查找") { run { await store.resolveAddFriend() } }
                    .disabled(store.addFriendHandle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.addFriendState == .resolving)
                    .accessibilityIdentifier("im.contacts.add.resolve")
            }
            if scenePhase == .active, let snapshot = store.resolvedAddFriend,
               let item = store.item(userID: snapshot.identity.userID.rawValue) {
                Section("当前关系") {
                    ContactRow(item: item, display: store.profileDisplay(for: item), avatarImage: store.profileAvatar(for: item))
                    switch item.relationship {
                    case .friend: NavigationLink("查看资料", value: ContactsRoute.contact(item.userID))
                    case .incomingRequest: Button("接受好友申请") { run { await store.accept(item) } }
                    case .outgoingRequest: Button("撤销好友申请") { run { await store.remove(item) } }
                    }
                }
            } else if scenePhase == .active, let snapshot = store.resolvedAddFriend {
                Section("用户") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snapshot.identity.displayName)
                        Text(snapshot.identity.handle.description).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("发送好友申请") { run { await store.sendFriendRequest() } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("im.contacts.add.submit")
                }
            }
            if let feedback = store.feedback {
                Section { Text(feedback).foregroundStyle(.secondary) }
            }
        }
        .groupedPageSurface()
        .navigationTitle("添加好友")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) {
            SearchField(title: "输入公开 ID，例如 @alice", text: $store.addFriendHandle,
                identifier: "im.contacts.add.handle")
                .disabled(store.addFriendState == .resolving)
        }
        .task(id: store.addFriendExpiration) {
            guard let deadline = store.addFriendExpiration else { return }
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            store.expireAddFriendResolution()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                actionTask?.cancel()
                store.invalidateAddFriendResolution()
            }
        }
        .onDisappear {
            actionTask?.cancel()
            store.resetAddFriend()
        }
    }

    private func run(_ operation: @escaping @MainActor @Sendable () async -> Void) {
        actionTask?.cancel()
        actionTask = Task { await operation() }
    }
}
