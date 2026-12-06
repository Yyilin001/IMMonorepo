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
            switch store.state {
            case .loading:
                ProgressView("正在加载联系人…")
            case .failed:
                ContentUnavailableView {
                    Label("无法读取联系人", systemImage: "person.crop.circle.badge.exclamationmark")
                } description: {
                    Text(store.readFeedback ?? "请检查网络或本地数据后重试。")
                } actions: {
                    Button("重新加载") { Task { await store.refresh(revalidateProfiles: true) } }
                }
            case .loaded:
                contactList
            }
        }
        .pageSurface()
        .navigationTitle("联系人")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            VStack {
                SocialProposalList(proposals: store.socialProposals,
                    prepare: { await store.prepareSocialProposal($0) },
                    discard: { await store.discardSocialProposal($0) })
                SocialPendingStatusView(pending: store.socialPending) { id in
                    await store.resumeSocialOperation(id)
                }
            }
        }
        .confirmationDialog("确认联系人操作", isPresented: Binding(
            get: { store.socialConfirmation != nil },
            set: { if !$0 { store.socialConfirmation = nil } }
        )) {
            Button("确认") { Task { await store.confirmSocialOperation() } }
        } message: {
            Text(store.socialConfirmation?.description ?? "")
        }
        .task { await store.observeSocialProposals() }
        .task { await store.observeSocialOperations() }
        .task { await store.observeProjectionChanges() }
        .refreshable { await store.refresh(revalidateProfiles: true) }
    }

    private var contactList: some View {
        List {
            if let message = store.readFeedback {
                Text(message).foregroundStyle(.secondary).accessibilityIdentifier("im.contacts.readFeedback")
            }
            if !searching {
                shortcuts
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 8, trailing: 20))
                    .listRowSeparator(.hidden)
            }
            Text(searching ? "搜索结果" : "我的好友")
                .font(.headline)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
                .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 2, trailing: 20))
                .listRowSeparator(.hidden)

            if store.hasEarlierFriends {
                Button("查看前面的好友") { Task { await store.loadEarlierFriends() } }
                    .accessibilityIdentifier("im.contacts.friends.load-earlier")
                Button("回到好友列表开头") { Task { await store.returnToFirstFriends() } }
                    .accessibilityIdentifier("im.contacts.friends.return-to-first")
            }
            if store.filteredFriends.isEmpty {
                ContentUnavailableView {
                    Label(searching ? "未找到联系人" : "还没有好友",
                          systemImage: searching ? "magnifyingglass" : "person.2")
                } description: {
                    Text(searching ? "试试其他昵称或公开账号" : "通过公开账号添加好友，开始聊天。")
                } actions: {
                    if searching {
                        Button("清除搜索") { store.searchQuery = "" }
                    } else {
                        Button("添加好友") { rootNavigation.push(ContactsRoute.addFriend) }
                            .buttonStyle(.borderedProminent)
                            .tint(.blue)
                    }
                }
                .listRowSeparator(.hidden)
            } else {
                ForEach(store.filteredFriends) { item in
                    NavigationLink(value: ContactsRoute.contact(item.userID)) {
                        ContactRow(item: item)
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowSeparatorTint(VisualStyle.separator)
                    .accessibilityIdentifier("im.contacts.friend.\(item.id)")
                    .id(item.id)
                    .modifier(ListViewportRow(viewport: store.friendsViewport, itemID: item.id, coordinateSpace: "im.contacts.friends.viewport"))
                }
                if store.canLoadMoreFriends {
                    contactLoadMoreButton("加载更多好友") { await store.loadMoreFriends() }
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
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

    private var searching: Bool {
        !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    private var shortcuts: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10))
                                                 : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            shortcut("新的朋友", symbol: "person.badge.plus.fill", tint: .orange,
                     route: .requests, count: store.incomingRequestCount)
                .accessibilityIdentifier("im.contacts.requests")
            shortcut("我的群组", symbol: "person.2.fill", tint: .blue, route: .groups)
                .accessibilityIdentifier("im.contacts.groups")
        }
    }

    private func shortcut(_ title: String, symbol: String, tint: Color,
                          route: ContactsRoute, count: Int = 0) -> some View {
        Button { rootNavigation.push(route) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if count > 0 {
                            UnreadBadge(count: UInt64(count)).fixedSize().offset(x: 6, y: -6)
                        }
                    }
                    .accessibilityHidden(true)
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(Color(uiColor: .secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(count > 0 ? "\(count) 个待处理申请" : "")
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
