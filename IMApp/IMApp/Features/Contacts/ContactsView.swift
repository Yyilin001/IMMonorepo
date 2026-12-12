import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

struct ContactsRootView: View {
    @Bindable var store: ContactsStore
    let rootNavigation: RootNavigationStore
    @State private var profilePageID = UUID()
    @State private var hoveredShortcut: ContactsRoute?
    @State private var isSearchPresented = false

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
                PullToSearch(
                    text: $store.searchQuery,
                    isPresented: $isSearchPresented,
                    prompt: "搜索好友",
                    guidance: "输入好友昵称或公开账号",
                    identifier: "im.contacts.search"
                ) { pull in
                    if isSearchPresented && !searching {
                        // 搜索引导页下方不挂载整个通讯录，避免辅助功能仍能选中隐藏行。
                        Color.clear
                    } else {
                        contactList.modifier(pull)
                    }
                }
            }
        }
        .pageSurface()
        .navigationTitle("联系人")
        .platformInlineNavigationTitle()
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
    }

    private var contactList: some View {
        let friends = store.filteredFriends
        return List {
            if let message = store.readFeedback {
                VStack(alignment: .leading) {
                    Text(message).foregroundStyle(.secondary).accessibilityIdentifier("im.contacts.readFeedback")
                    Button("重试") { Task { await store.refresh() } }
                }
            }
            if !searching {
                shortcuts
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 8, trailing: 20))
                    .listRowSeparator(.hidden)
            }
            Text(searching ? "搜索结果" : "我的好友")
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 2, trailing: 16))
                .listRowSeparator(.hidden)

            if friends.isEmpty {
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
                ForEach(friends) { item in
                    let isSelected = rootNavigation.highlightedContactsRoute == .contact(item.userID)
                    Button {
                        KeyboardDismissal.dismiss()
                        rootNavigation.push(ContactsRoute.contact(item.userID))
                    } label: {
                        HStack(spacing: 8) {
                            ContactRow(item: item)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .listRowBackground(isSelected ? VisualStyle.accent.opacity(0.14) : nil)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                    .listRowSeparatorTint(VisualStyle.separator)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("im.contacts.friend.\(item.id)")
                    .modifier(ListViewportRow(viewport: store.friendsViewport, itemID: item.id, coordinateSpace: "im.contacts.friends.viewport"))
                }
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 44)
        .platformScrollDismissesKeyboardImmediately()
        .modifier(ListViewportContainer(viewport: store.friendsViewport, coordinateSpace: "im.contacts.friends.viewport"))
        .accessibilityIdentifier("im.contacts.list")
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
        let isSelected = rootNavigation.highlightedContactsRoute == route
        let isHovered = hoveredShortcut == route
        return Button { rootNavigation.push(route) } label: {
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
                    .lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(
                isSelected
                    ? VisualStyle.accent.opacity(0.14)
                    : (isHovered ? Color.primary.opacity(0.08) : PlatformSystemColors.secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(VisualStyle.accent.opacity(0.45), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredShortcut = route
            } else if hoveredShortcut == route {
                hoveredShortcut = nil
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(count > 0 ? "\(count) 个待处理申请" : "")
    }
}
