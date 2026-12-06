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

    private var canSearch: Bool {
        !store.addFriendHandle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            store.addFriendState != .resolving
    }

    private func search() {
        guard canSearch else { return }
        run { await store.resolveAddFriend() }
    }

    var body: some View {
        List {
            if store.addFriendState == .resolving {
                ProgressView("正在查找…")
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
            } else if store.resolvedAddFriend == nil && store.feedback == nil {
                ContentUnavailableView("通过公开账号添加好友", systemImage: "person.badge.plus",
                    description: Text("输入对方的完整账号，例如 @alice。"))
                    .listRowSeparator(.hidden)
            }
            if scenePhase == .active, let snapshot = store.resolvedAddFriend,
               let item = store.item(userID: snapshot.identity.userID.rawValue) {
                Section("当前关系") {
                    ContactRow(item: item)
                    switch item.relationship {
                    case .friend: NavigationLink("查看资料", value: ContactsRoute.contact(item.userID))
                    case .incomingRequest: Button("接受好友申请") { run { await store.accept(item) } }
                    case .outgoingRequest: Button("撤销好友申请") { run { await store.remove(item) } }
                    }
                }
            } else if scenePhase == .active, let snapshot = store.resolvedAddFriend {
                Section("用户") {
                    HStack(spacing: 14) {
                        AvatarPlaceholder(title: snapshot.identity.displayName, size: 48)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(snapshot.identity.displayName).font(.body.weight(.medium))
                            Text(snapshot.identity.handle.description).font(.subheadline).foregroundStyle(.secondary)
                        }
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
        .listStyle(.plain)
        .pageSurface()
        .scrollDismissesKeyboard(.immediately)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("查找", action: search)
                    .disabled(!canSearch)
                    .accessibilityIdentifier("im.contacts.add.resolve")
            }
        }
        .navigationTitle("添加好友")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) {
            SearchField(title: "搜索公开账号", text: $store.addFriendHandle,
                identifier: "im.contacts.add.handle")
                .onSubmit(of: .search, search)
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
