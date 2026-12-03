import IMV2ClientKit
import IMV2Core
import QuickLook
import SwiftUI

struct V2FavoriteMessagesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: V2ConversationListStore
    @State private var selected: UUID?

    var body: some View {
        NavigationStack {
            List {
                if let feedback = store.favoritesFeedback {
                    Text(feedback).foregroundStyle(.secondary)
                    Button("重试") { Task { await store.loadFavorites() } }
                }
                if store.favoriteMessages.isEmpty && store.favoritesFeedback == nil {
                    if store.isLoadingFavorites { ProgressView("正在读取收藏…") }
                    else { ContentUnavailableView("暂无收藏", systemImage: "star", description: Text("长按消息后选择「收藏」。")) }
                }
                ForEach(store.favoriteMessages, id: \.snapshot.id) { item in
                    Button { selected = item.snapshot.id } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.snapshot.sourceName).font(.caption).foregroundStyle(.secondary)
                            Text(item.snapshot.text.isEmpty ? item.snapshot.attachments.map(\.name).joined(separator: "、") : item.snapshot.text)
                                .lineLimit(2)
                            FavoriteStatus(item: item)
                        }
                    }
                    .accessibilityHint("查看收藏快照")
                    .accessibilityIdentifier("v2.message.favorite.item.\(item.snapshot.id.uuidString)")
                    .swipeActions {
                        Button("删除", role: .destructive) { Task { await store.deleteFavorite(item.snapshot.id) } }
                    }
                }
                if store.favoritesNextCursor != nil {
                    Button("加载更多收藏") { Task { await store.loadMoreFavorites() } }
                        .disabled(store.isLoadingFavorites)
                }
            }
            .accessibilityIdentifier("v2.message.favorites.list")
            .navigationTitle("收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .navigationDestination(item: $selected) { id in
                FavoriteDetailPage(id: id, store: store)
            }
        }
        .task { await store.observeFavorites() }
    }
}

private struct FavoriteStatus: View {
    let item: V2LocalFavorite
    var body: some View {
        HStack {
            Text(Date(timeIntervalSince1970: Double(item.snapshot.savedAtMS) / 1000),
                 format: .dateTime.year().month().day().hour().minute())
            switch item.state {
            case .pending: Text("待同步")
            case .failed: Text("未能收藏，原消息已变化、不可读取或内容过大")
            case .saved: EmptyView()
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

private struct FavoriteDetailPage: View {
    let id: UUID
    let store: V2ConversationListStore
    @State private var item: V2LocalFavorite?
    @State private var loaded = false
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView {
                    Label("无法读取收藏", systemImage: "exclamationmark.circle")
                } actions: {
                    Button("重试") { attempt += 1 }
                }
            } else if let item {
                FavoriteDetail(item: item, store: store)
            } else if loaded {
                ContentUnavailableView("此收藏已移除", systemImage: "star.slash")
            } else {
                ProgressView("正在读取收藏…")
            }
        }
        .navigationTitle("收藏详情")
        .task(id: attempt) {
            failed = false
            do {
                try await store.observeFavorite(id: id) { item = $0; loaded = true }
            } catch is CancellationError { } catch { failed = true }
        }
    }
}

private struct FavoriteDetail: View {
    let item: V2LocalFavorite
    let store: V2ConversationListStore
    @Environment(\.dismiss) private var dismiss
    @State private var opening: V2FavoriteAttachment?
    @State private var lease: V2ConversationMediaFileLease?
    @State private var preview: URL?
    @State private var feedback: String?
    @State private var confirmDelete = false

    var body: some View {
        List {
            Section {
                Text(item.snapshot.senderName).font(.headline)
                Text(item.snapshot.sourceName)
                Text(Date(timeIntervalSince1970: Double(item.snapshot.messageTimeMS) / 1000), format: .dateTime)
                FavoriteStatus(item: item)
            }
            if let reply = item.snapshot.replyPreview, !reply.isEmpty { Label(reply, systemImage: "arrowshape.turn.up.left").foregroundStyle(.secondary) }
            if !item.snapshot.text.isEmpty {
                V2RichMessageText(text: item.snapshot.text, entities: item.snapshot.entities)
                    .textSelection(.enabled)
            }
            if !item.snapshot.attachments.isEmpty {
                Section("附件") {
                    ForEach(item.snapshot.attachments.indices, id: \.self) { i in
                        let attachment = item.snapshot.attachments[i]
                        Button { opening = attachment } label: {
                            Label(attachment.name, systemImage: "paperclip")
                        }
                        .disabled(item.state != .saved || opening != nil)
                    }
                    if opening != nil { ProgressView("读取附件…") }

                }
            }
            if let feedback { Text(feedback).foregroundStyle(.secondary) }
            Button("删除这份收藏", role: .destructive) { confirmDelete = true }
        }
        .navigationTitle("收藏详情")
        .confirmationDialog("删除这份收藏？", isPresented: $confirmDelete) {
            Button("删除", role: .destructive) { Task {
                if await store.deleteFavorite(item.snapshot.id) { dismiss() }
                else { feedback = "无法移除收藏，请重试。" }
            } }
        }
        .task(id: opening) {
            guard let opening else { return }
            defer { self.opening = nil }
            do {
                let file = try await store.favoriteFile(opening, in: item.snapshot.id)
                try Task.checkCancellation()
                lease = file; feedback = nil; preview = file.fileURL
            } catch is CancellationError { } catch { feedback = "无法读取附件，请稍后重试。" }
        }
        .quickLookPreview($preview)
        .onChange(of: preview) { _, value in if value == nil { lease = nil } }
    }
}
