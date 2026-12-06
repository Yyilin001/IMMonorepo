import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit

struct ContactsRootView: View {
    @Bindable var store: ContactsStore
    let rootNavigation: RootNavigationStore
    @State private var profilePageID = UUID()

    var body: some View {
        Group {
            Group {
                switch store.state {
                case .loading:
                    ProgressView("正在加载联系人…")
                case .failed:
                    ContentUnavailableView("无法读取联系人", systemImage: "person.crop.circle.badge.exclamationmark", description: Text(store.readFeedback ?? "请检查网络或本地数据后重试。"))
                case .loaded:
                    contactList
                }
            }
            .groupedPageSurface()
            .navigationTitle("联系人")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge:.bottom) { VStack { SocialProposalList(proposals:store.socialProposals,prepare:{await store.prepareSocialProposal($0)},discard:{await store.discardSocialProposal($0)})
                SocialPendingStatusView(pending:store.socialPending) { id in await store.resumeSocialOperation(id) } } }
            .confirmationDialog("确认联系人操作",isPresented:Binding(get:{store.socialConfirmation != nil},set:{if !$0 {store.socialConfirmation=nil}})) { Button("确认") { Task {await store.confirmSocialOperation()} } } message: { Text(store.socialConfirmation?.description ?? "") }
            .task { await store.observeSocialProposals() }
            .task { await store.observeSocialOperations() }
            .task { await store.observeProjectionChanges() }
            .refreshable { await store.refresh(revalidateProfiles: true) }
        }
    }

    @ViewBuilder
    private var contactList: some View {
        List {
            if let message = store.readFeedback {
                Text(message).foregroundStyle(.secondary).accessibilityIdentifier("im.contacts.readFeedback")
            }
            NavigationLink(value: ContactsRoute.requests) {
                HStack(spacing: 14) {
                    Image(systemName: "person.badge.plus")
                        .font(.title3).foregroundStyle(VisualStyle.accent)
                        .frame(width: 48, height: 48)
                        .background(VisualStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("新的朋友").font(.body.weight(.semibold))
                        Text("好友申请与邀请").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if store.incomingRequestCount > 0 { UnreadBadge(count: UInt64(store.incomingRequestCount)) }
                }.padding(.vertical, 8)
            }
            .accessibilityValue(store.incomingRequestCount == 0 ? "" : "\(store.incomingRequestCount) 个待处理申请")
            .accessibilityIdentifier("im.contacts.requests")

            NavigationLink(value: ContactsRoute.groups) {
                HStack(spacing: 14) {
                    Image(systemName: "person.2")
                        .font(.title3).foregroundStyle(.blue)
                        .frame(width: 48, height: 48)
                        .background(.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("我的群组").font(.body.weight(.semibold))
                        Text("查看、创建和加入群聊").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 8)
            }
            .accessibilityIdentifier("im.contacts.groups")

            Section("我的好友") {
                if store.hasEarlierFriends {
                    Button("查看前面的好友") { Task { await store.loadEarlierFriends() } }
                        .accessibilityIdentifier("im.contacts.friends.load-earlier")
                    Button("回到好友列表开头") { Task { await store.returnToFirstFriends() } }
                        .accessibilityIdentifier("im.contacts.friends.return-to-first")
                }
                if store.filteredFriends.isEmpty {
                    ContentUnavailableView(
                        store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "暂无好友" : "未找到联系人",
                        systemImage: "person.2"
                    )
                } else {
                    ForEach(store.filteredFriends) { item in
                        NavigationLink(value: ContactsRoute.contact(item.userID)) {
                            ContactRow(item: item, display: store.profileDisplay(for: item), avatarImage: store.profileAvatar(for: item))
                        }
                        .accessibilityIdentifier("im.contacts.friend.\(item.id)")
                        .id(item.id)
                        .modifier(ListViewportRow(viewport: store.friendsViewport, itemID: item.id, coordinateSpace: "im.contacts.friends.viewport"))
                    }
                    if store.canLoadMoreFriends {
                        contactLoadMoreButton("加载更多好友") { await store.loadMoreFriends() }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .groupedPageSurface()
        .modifier(ListViewportContainer(viewport: store.friendsViewport, coordinateSpace: "im.contacts.friends.viewport"))
        .accessibilityIdentifier("im.contacts.list")
        .safeAreaInset(edge: .top) {
            SearchField(title: "搜索好友", text: $store.searchQuery, identifier: "im.contacts.search")
        }
        .task(id: store.searchQuery) {
            guard !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                await store.refreshFriendSearch()
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await store.refreshFriendSearch()
        }
        .authorPresentationPage(context: .list(profilePageID))
    }

    private func contactLoadMoreButton(
        _ title: String,
        action: @escaping @MainActor @Sendable () async -> Void
    ) -> some View {
        HStack {
            Spacer()
            if store.isLoadingMoreContacts {
                ProgressView().accessibilityLabel("正在加载更多联系人")
            } else {
                Button(title) { Task { await action() } }
                    .onAppear {
                        // A programmatic scroll to an anchor can materialize this
                        // footer before the List has settled on its restored window.
                        guard store.friendsViewport.restoration == nil else { return }
                        Task { await action() }
                    }
            }
            Spacer()
        }
    }
}
