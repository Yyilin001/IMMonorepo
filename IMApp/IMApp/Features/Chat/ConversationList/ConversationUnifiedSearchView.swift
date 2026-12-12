import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

/// 会话列表搜索结果页：同时展示匹配的「会话」与按会话聚合的「聊天记录」。
struct ConversationUnifiedSearchView: View {
    let store: ConversationListStore
    let query: String
    let navigation: RootNavigationStore

    @Environment(\.avatarPipeline) private var avatarPipeline
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var searchStore: ConversationSearchStore?
    @State private var profilePageID = UUID()

    private var secondaryText: Color {
        contrast == .increased ? .secondary : .primary.opacity(0.55)
    }

    private var groupRoomIDs: [RoomID] {
        searchStore?.roomGroups.map(\.roomID) ?? []
    }

    var body: some View {
        let _ = avatarPipeline?.localDisplayRevision
        let matched = store.matchingConversations(query: query, localDisplay: avatarPipeline?.localDisplay)
        let hasMatchedConversations = !matched.pending.isEmpty || !matched.conversations.isEmpty
        let showEmptyState = !hasMatchedConversations && (searchStore?.hasNoResults ?? !store.hasMessageSearcher)

        Group {
            if showEmptyState {
                ContentUnavailableView.search(text: query)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if hasMatchedConversations {
                        Section("会话") {
                            ForEach(matched.pending) { row in
                                if case let .pending(request, status) = row {
                                    Button {
                                        KeyboardDismissal.dismiss()
                                        navigation.pushConversation(
                                            .localDirect(.init(operationID: DirectRoomOperationID(uuid: request.work.id)))
                                        )
                                    } label: {
                                        HStack(spacing: 14) {
                                            AuthorizedAvatarView(
                                                key: .init(userID: request.command.targetUserID, context: .relationship),
                                                size: 52
                                            )
                                            VStack(alignment: .leading, spacing: 5) {
                                                Text(request.publicIdentity?.displayName ?? "聊天")
                                                    .font(.body.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                Text(status)
                                                    .font(.subheadline)
                                                    .foregroundStyle(secondaryText)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                        }
                                        .padding(.vertical, 6)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                                }
                            }
                            ForEach(matched.conversations) { item in
                                Button {
                                    guard let roomID = try? RoomID(item.id) else { return }
                                    KeyboardDismissal.dismiss()
                                    store.prefetchRoomOnEntry(roomID: item.id)
                                    navigation.pushConversation(.init(roomID: roomID))
                                } label: {
                                    ConversationSummaryRow(item: item, secondaryText: secondaryText)
                                        .equatable()
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                                .accessibilityIdentifier("im.conversation.search.room.\(item.id)")
                            }
                        }
                    }

                    if let searchStore {
                        messageSearchSection(searchStore: searchStore)
                    }
                }
                .listStyle(.plain)
                .platformScrollDismissesKeyboardImmediately()
            }
        }
        .pageSurface()
        .authorPresentationPage(context: .list(profilePageID))
        .task(id: query) {
            let active: ConversationSearchStore
            if let existing = searchStore {
                active = existing
            } else if let created = store.messageSearchStore(scope: .allMessages, pageLimit: 100) {
                searchStore = created
                active = created
            } else {
                return
            }
            active.query = query
            await active.searchIfNeeded(debounce: true)
        }
        .task(id: searchStore.map(ObjectIdentifier.init)) {
            guard let searchStore else { return }
            await searchStore.observeIndexState()
        }
        .task(id: groupRoomIDs) {
            guard let searchStore else { return }
            for roomID in groupRoomIDs where store.item(for: roomID.rawValue) == nil {
                guard !Task.isCancelled else { return }
                await searchStore.loadConversationContext(for: roomID)
            }
        }
    }

    @ViewBuilder
    private func messageSearchSection(searchStore: ConversationSearchStore) -> some View {
        switch searchStore.state {
        case .idle:
            EmptyView()
        case .loading:
            Section("聊天记录") {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在搜索聊天记录…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }
        case .indexing:
            Section("聊天记录") {
                Label("正在建立搜索索引，完成后即可搜索聊天记录。", systemImage: "magnifyingglass.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }
        case .failed:
            Section("聊天记录") {
                HStack {
                    Label("暂时无法搜索聊天记录", systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重试") { Task { await searchStore.search(debounce: false) } }
                        .font(.subheadline)
                }
                .padding(.vertical, 4)
            }
        case .loaded:
            if !searchStore.hasNoResults {
                Section("聊天记录") {
                    if searchStore.isCatchingUp {
                        Label("搜索索引正在追赶最新消息，最新内容可能暂未显示。", systemImage: "clock.arrow.circlepath")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(searchStore.roomGroups) { group in
                        Button {
                            handleGroupSelection(group)
                        } label: {
                            ConversationMessageSearchGroupRow(
                                group: group,
                                item: store.item(for: group.roomID.rawValue),
                                context: searchStore.roomContexts[group.roomID],
                                hasMoreGlobalResults: searchStore.canLoadMore,
                                secondaryText: secondaryText
                            )
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                        .accessibilityIdentifier("im.conversation.search.message-group.\(group.roomID.rawValue)")
                    }
                    if let failure = searchStore.paginationFailure {
                        if failure == .invalidContinuation {
                            Button("重新搜索聊天记录") { Task { await searchStore.search(debounce: false) } }
                        } else {
                            Label("未能加载更多，请重试。", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if searchStore.canLoadMore {
                        Button {
                            Task { await searchStore.loadMore() }
                        } label: {
                            HStack {
                                Spacer()
                                if searchStore.isLoadingMore {
                                    ProgressView()
                                } else {
                                    Text("加载更多聊天记录")
                                        .font(.subheadline)
                                        .foregroundStyle(VisualStyle.accent)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 6)
                        }
                        .disabled(searchStore.isLoadingMore)
                        .accessibilityIdentifier("im.conversation.search.messages.load-more")
                    }
                }
            }
        }
    }

    private func handleGroupSelection(_ group: MessageSearchRoomGroup) {
        KeyboardDismissal.dismiss()
        if group.count > 1 {
            navigation.push(ConversationMessageSearchRoute(roomID: group.roomID, initialQuery: query))
        } else {
            let hit = group.latestHit
            store.prefetchRoomOnEntry(roomID: hit.roomID.rawValue, focusedMessageID: hit.messageID)
            navigation.pushConversation(.init(roomID: hit.roomID, messageID: hit.messageID))
        }
    }
}

private struct ConversationMessageSearchGroupRow: View {
    let group: MessageSearchRoomGroup
    let item: ConversationListItem?
    let context: ClientConversationLookupContext?
    let hasMoreGlobalResults: Bool
    let secondaryText: Color
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 52

    private var label: ConversationLabel {
        if let item { return ConversationLabel(item: item) }
        return ConversationLabel(context: context)
    }

    var body: some View {
        switch label {
        case .profile(let key):
            ProfilePresentationView(key: key, size: avatarSize) { profile in
                rowContent(title: profile.name ?? "会话") {
                    ProfileAvatar(user: profile, size: avatarSize)
                }
            }
        case .group(let title):
            rowContent(title: title) {
                AuthorizedGroupAvatarView(roomID: group.roomID, size: avatarSize, fallbackTitle: title)
            }
        case .unavailable:
            rowContent(title: "会话") {
                AvatarPlaceholder(size: avatarSize)
            }
        }
    }

    private func rowContent(title: String, @ViewBuilder avatar: () -> some View) -> some View {
        HStack(spacing: 14) {
            avatar()
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.formattedTimestamp(group.latestHit.createdAt))
                        .font(.caption)
                        .foregroundStyle(secondaryText)
                }
                HStack(spacing: 6) {
                    if group.count > 1 {
                        Text("\(group.count)\(hasMoreGlobalResults ? "+" : "") 条相关聊天记录")
                            .font(.subheadline)
                            .foregroundStyle(secondaryText)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    } else {
                        Text(MessageSearchView.highlightedBody(group.latestHit))
                            .font(.subheadline)
                            .foregroundStyle(secondaryText)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    fileprivate static func formattedTimestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(.dateTime.hour().minute())
        }
        return date.formatted(.dateTime.month().day().hour().minute())
    }
}

/// 单会话内匹配消息的二级列表页：展示该会话下全部匹配记录，点按后跳转并定位到对应消息。
struct ConversationRoomMessageSearchView: View {
    @Bindable var searchStore: ConversationSearchStore
    let conversationStore: ConversationListStore
    let roomID: RoomID
    let onSelect: (MessageSearchHit) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var profilePageID = UUID()

    private var secondaryText: Color {
        contrast == .increased ? .secondary : .primary.opacity(0.55)
    }

    private var roomContext: ClientConversationLookupContext? {
        searchStore.roomContexts[roomID]
    }

    private var conversationLabel: ConversationLabel {
        if let item = conversationStore.item(for: roomID.rawValue) {
            return ConversationLabel(item: item)
        }
        return ConversationLabel(context: roomContext)
    }

    var body: some View {
        Group {
            switch searchStore.state {
            case .idle:
                ContentUnavailableView(
                    "搜索聊天记录",
                    systemImage: "magnifyingglass",
                    description: Text("输入关键词查找当前会话中的历史消息。")
                )
            case .indexing:
                ContentUnavailableView(
                    "正在建立搜索索引",
                    systemImage: "magnifyingglass.circle",
                    description: Text("完成后即可搜索历史消息。")
                )
            case .loading:
                ProgressView("正在搜索…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed:
                ContentUnavailableView {
                    Label("无法搜索聊天记录", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("请稍后重试。")
                } actions: {
                    Button("重试") { Task { await searchStore.search(debounce: false) } }
                }
            case .loaded:
                if searchStore.hasNoResults {
                    ContentUnavailableView.search(text: searchStore.query)
                } else {
                    List {
                        Section {
                            if searchStore.isCatchingUp {
                                Label("搜索索引正在追赶最新消息，最新内容可能暂未显示。", systemImage: "clock.arrow.circlepath")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(searchStore.hits) { hit in
                                Button {
                                    onSelect(hit)
                                } label: {
                                    ConversationRoomSearchHitRow(
                                        hit: hit,
                                        authorKey: roomContext?.authorKey(
                                            for: hit.senderUserID,
                                            in: hit.roomID,
                                            actorUserID: searchStore.currentActorUserID
                                        ),
                                        isOutgoing: hit.senderUserID == searchStore.currentActorUserID,
                                        secondaryText: secondaryText
                                    )
                                }
                                .buttonStyle(.plain)
                                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                                .accessibilityIdentifier("im.conversation.room-search.result.\(hit.messageID.rawValue)")
                            }
                            if let failure = searchStore.paginationFailure {
                                VStack(alignment: .leading, spacing: 6) {
                                    Label(
                                        failure == .invalidContinuation
                                            ? "后续结果暂不可用，请重新搜索。"
                                            : "未能加载更多，已保留当前结果。",
                                        systemImage: "exclamationmark.triangle"
                                    )
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    if failure == .invalidContinuation {
                                        Button("重新搜索") { Task { await searchStore.search(debounce: false) } }
                                            .font(.footnote)
                                    }
                                }
                            }
                            if searchStore.canLoadMore {
                                Button {
                                    Task { await searchStore.loadMore() }
                                } label: {
                                    HStack {
                                        Spacer()
                                        if searchStore.isLoadingMore {
                                            ProgressView()
                                        } else {
                                            Text("继续加载")
                                                .font(.subheadline)
                                                .foregroundStyle(VisualStyle.accent)
                                        }
                                        Spacer()
                                    }
                                    .padding(.vertical, 6)
                                }
                                .disabled(searchStore.isLoadingMore)
                                .accessibilityIdentifier("im.conversation.room-search.load-more")
                            }
                        } header: {
                            Text("「\(searchStore.query)」共找到 \(searchStore.hits.count)\(searchStore.canLoadMore ? "+" : "") 条相关聊天记录")
                        }
                    }
                    .listStyle(.plain)
                    .platformScrollDismissesKeyboardImmediately()
                }
            }
        }
        .pageSurface()
        .navigationTitle("聊天记录")
        .platformInlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .principal) {
                ConversationLabelView(label: conversationLabel)
                    .font(.headline)
                    .lineLimit(1)
            }
        }
        .authorPresentationPage(context: .list(profilePageID))
        .task(id: roomID) {
            await searchStore.loadConversationContext(for: roomID)
        }
        .task(id: searchStore.query) {
            await searchStore.searchIfNeeded(debounce: false)
        }
        .task {
            await searchStore.observeIndexState()
        }
    }
}

private struct ConversationRoomSearchHitRow: View {
    let hit: MessageSearchHit
    let authorKey: ProfileViewLookupKey?
    let isOutgoing: Bool
    let secondaryText: Color
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 40

    var body: some View {
        if let authorKey {
            ProfilePresentationView(key: authorKey, size: avatarSize) { profile in
                rowContent(senderName: isOutgoing ? "我" : (profile.name ?? "成员")) {
                    ProfileAvatar(user: profile, size: avatarSize)
                }
            }
        } else {
            rowContent(senderName: isOutgoing ? "我" : "成员") {
                AvatarPlaceholder(title: isOutgoing ? "我" : nil, size: avatarSize)
            }
        }
    }

    private func rowContent(senderName: String, @ViewBuilder avatar: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 12) {
            avatar()
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(senderName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(ConversationMessageSearchGroupRow.formattedTimestamp(hit.createdAt))
                        .font(.caption)
                        .foregroundStyle(secondaryText)
                }
                Text(MessageSearchView.highlightedBody(hit))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}
