import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit

struct FriendRequestsView: View {
    @Bindable var store: ContactsStore
    @State private var actionTask: Task<Void, Never>?
    @State private var profilePageID = UUID()
    @State private var userProfile: UserProfileTarget?

    var body: some View {
        List {
            if store.incomingRequests.isEmpty && store.outgoingRequests.isEmpty &&
                !store.hasEarlierIncomingRequests && !store.hasEarlierOutgoingRequests &&
                store.incomingRequestsNextCursor == nil && store.outgoingRequestsNextCursor == nil {
                ContentUnavailableView {
                    Label("暂无好友申请", systemImage: "person.2")
                } description: {
                    Text("收到和发出的申请会显示在这里。")
                } actions: {
                    NavigationLink("添加好友", value: ContactsRoute.addFriend)
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                }
                .listRowSeparator(.hidden)
            } else {
                requests
            }
            if let feedback = store.feedback {
                Section { Text(feedback).foregroundStyle(.secondary) }
            }
        }
        .modifier(ListViewportContainer(viewport: store.requestsViewport, coordinateSpace: "im.contacts.requests.viewport"))
        .listStyle(.plain)
        .pageSurface()
        .navigationTitle("新的朋友")
        .navigationBarTitleDisplayMode(.inline)
        .authorPresentationPage(context: .list(profilePageID))
        .userProfileSheet(item: $userProfile)
        .onDisappear { actionTask?.cancel() }
    }

    @ViewBuilder
    private var requests: some View {
        Section("收到的申请") {
            if store.hasEarlierIncomingRequests {
                Button("查看前面的收到申请") { run { await store.loadEarlierIncomingRequests() } }
                    .accessibilityIdentifier("im.contacts.incoming.load-earlier")
            }
            if store.incomingRequests.isEmpty {
                Text("暂无待处理申请").foregroundStyle(.secondary)
            }
            ForEach(store.incomingRequests) { item in
                VStack(alignment: .leading, spacing: 8) {
                    profileButton(item)
                    HStack {
                        Button("接受") { run { await store.accept(item) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(store.isUpdating(item))
                            .accessibilityIdentifier("im.contacts.request.accept.\(item.id)")
                        Button("拒绝", role: .destructive) { run { await store.reject(item) } }
                            .buttonStyle(.bordered)
                            .disabled(store.isUpdating(item))
                            .accessibilityIdentifier("im.contacts.request.reject.\(item.id)")
                    }
                    .padding(.leading, 62)
                }
                .id(item.id)
                .modifier(ListViewportRow(viewport: store.requestsViewport, itemID: item.id, coordinateSpace: "im.contacts.requests.viewport"))
            }
            if store.incomingRequestsNextCursor != nil {
                loadMoreButton("加载更多收到的申请") { await store.loadMoreIncomingRequests() }
            }
        }
        Section("已发出的申请") {
            if store.hasEarlierOutgoingRequests {
                Button("查看前面的已发申请") { run { await store.loadEarlierOutgoingRequests() } }
                    .accessibilityIdentifier("im.contacts.outgoing.load-earlier")
            }
            if store.outgoingRequests.isEmpty {
                Text("暂无已发申请").foregroundStyle(.secondary)
            }
            ForEach(store.outgoingRequests) { item in
                VStack(alignment: .leading, spacing: 8) {
                    profileButton(item)
                    Button("撤销申请", role: .destructive) { run { await store.remove(item) } }
                        .buttonStyle(.bordered)
                        .disabled(store.isUpdating(item))
                        .padding(.leading, 62)
                        .accessibilityIdentifier("im.contacts.request.cancel.\(item.id)")
                }
                .id(item.id)
                .modifier(ListViewportRow(viewport: store.requestsViewport, itemID: item.id, coordinateSpace: "im.contacts.requests.viewport"))
            }
            if store.outgoingRequestsNextCursor != nil {
                loadMoreButton("加载更多已发申请") { await store.loadMoreOutgoingRequests() }
            }
        }
    }

    private func profileButton(_ item: ContactListItem) -> some View {
        Button {
            userProfile = .init(key: .init(userID: item.userID, context: .relationship))
        } label: {
            ContactRow(item: item)
        }
        .buttonStyle(.plain)
    }

    private func run(_ operation: @escaping @MainActor @Sendable () async -> Void) {
        actionTask?.cancel()
        actionTask = Task { await operation() }
    }

    private func loadMoreButton(
        _ title: String,
        action: @escaping @MainActor @Sendable () async -> Void
    ) -> some View {
        HStack {
            Spacer()
            if store.isLoadingMoreContacts {
                ProgressView().accessibilityLabel("正在加载更多联系人")
            } else {
                Button(title) { run(action) }
            }
            Spacer()
        }
    }
}
