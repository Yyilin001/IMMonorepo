import IMClientKit
import IMCore
import QuickLook
import SwiftUI

struct FavoriteMessagesSheet: View {
    @State private var favoritesPath = NavigationPath()

    @Environment(\.dismiss) private var dismiss
    @Bindable var store: ConversationListStore
    var usesNavigationStack: Bool = true
    var onSelectFavorite: ((UUID) -> Void)? = nil
    @State private var selected: UUID?

    private var favoritesList: some View {
        PlatformGroupedList {
            if let feedback = store.favoritesFeedback {
                Text(feedback).foregroundStyle(.secondary)
                Button("重试") { Task { await store.loadFavorites() } }
                    .buttonStyle(PlatformListRowButtonStyle())
            }
            if store.favoriteMessages.isEmpty && store.favoritesFeedback == nil {
                if store.isLoadingFavorites { ProgressView("正在读取收藏…") }
                else { ContentUnavailableView("暂无收藏", systemImage: "star", description: Text("长按消息后选择「收藏」。")) }
            }
            ForEach(store.favoriteMessages, id: \.snapshot.id) { item in
                Button {
                    if let onSelectFavorite {
                        onSelectFavorite(item.snapshot.id)
                    } else {
                        selected = item.snapshot.id
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.snapshot.sourceName).font(.caption).foregroundStyle(.secondary)
                        Text(item.snapshot.text.isEmpty ? item.snapshot.attachments.map(\.name).joined(separator: "、") : item.snapshot.text)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        FavoriteStatus(item: item)
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(PlatformListRowButtonStyle())
                .accessibilityHint("查看收藏快照")
                .accessibilityIdentifier("im.message.favorite.item.\(item.snapshot.id.uuidString)")
                .contextMenu {
                    Button("删除", role: .destructive) { Task { await store.deleteFavorite(item.snapshot.id) } }
                }
                .swipeActions {
                    Button("删除", role: .destructive) { Task { await store.deleteFavorite(item.snapshot.id) } }
                }
            }
            if store.favoritesNextCursor != nil {
                Button("加载更多收藏") { Task { await store.loadMoreFavorites() } }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .disabled(store.isLoadingFavorites)
            }
        }
        .groupedPageSurface()
        .accessibilityIdentifier("im.message.favorites.list")
        .navigationTitle("收藏")
        .platformInlineNavigationTitle()
        .task { await store.observeFavorites() }
    }

    var body: some View {
        if usesNavigationStack {
            NavigationStack(path: $favoritesPath) {
                favoritesList
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
                    .navigationDestination(item: $selected) { id in
                        FavoriteDetailPage(id: id, store: store)
                    }
            }
        } else {
            favoritesList
        }
    }
}

private struct FavoriteStatus: View {
    let item: LocalFavorite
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

struct FavoriteDetailPage: View {
    let id: UUID
    let store: ConversationListStore
    @State private var model = FavoriteDetailPageModel()

    var body: some View {
        Group {
            switch model.state {
            case .failed:
                ContentUnavailableView {
                    Label("无法读取收藏", systemImage: "exclamationmark.circle")
                } actions: {
                    Button("重试") { model.retry() }
                }
            case .loaded(let item):
                if let item {
                    FavoriteDetail(item: item, store: store)
                } else {
                    ContentUnavailableView("此收藏已移除", systemImage: "star.slash")
                }
            case .loading:
                ProgressView("正在读取收藏…")
            }
        }
        .navigationTitle("收藏详情")
        .task(id: model.attempt) {
            await model.observe(id: id, store: store)
        }
    }
}

private struct FavoriteDetail: View {
    let item: LocalFavorite
    let store: ConversationListStore
    @Environment(\.dismiss) private var dismiss
    @State private var opening: FavoriteAttachment?
    @State private var export: FavoriteAttachment?
    @State private var shareLease: ConversationMediaFileLease?
    @State private var exportFailure: String?
    @State private var model = FavoriteDetailModel()
    @State private var confirmDelete = false

    var body: some View {
        PlatformGroupedList {
            Section {
                Text(item.snapshot.senderName).font(.headline)
                Text(item.snapshot.sourceName)
                Text(Date(timeIntervalSince1970: Double(item.snapshot.messageTimeMS) / 1000), format: .dateTime)
                FavoriteStatus(item: item)
            }
            if let reply = item.snapshot.replyPreview, !reply.isEmpty { Label(reply, systemImage: "arrowshape.turn.up.left").foregroundStyle(.secondary) }
            if !item.snapshot.text.isEmpty {
                RichMessageText(text: item.snapshot.text, entities: item.snapshot.entities)
                    .textSelection(.enabled)
            }
            if !item.snapshot.attachments.isEmpty {
                Section("附件") {
                    ForEach(item.snapshot.attachments, id: \.mediaID) { attachment in
                        HStack {
                            Button { opening = attachment } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(attachment.name).lineLimit(2)
                                        Text(ResourceDisplay.bytes(attachment.byteCount)).font(.caption).foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: ResourceDisplay.symbol(MediaPresentation.kind(forContentType: attachment.contentType)))
                                }
                            }
                            .buttonStyle(.borderless)
                            Spacer()
                            Button("分享原件", systemImage: "square.and.arrow.up") { export = attachment }
                                .buttonStyle(.borderless)
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .disabled(item.state != .saved || opening != nil || export != nil)
                    }
                    if opening != nil || export != nil { ProgressView("正在读取附件") }
                    if let exportFailure { Text(exportFailure).font(.footnote) }

                }
            }
            if let feedback = model.feedback { Text(feedback).foregroundStyle(.secondary) }
            Section {
                Button("删除这份收藏", role: .destructive) { confirmDelete = true }
                    .buttonStyle(PlatformDestructiveRowButtonStyle())
            }
        }
        .groupedPageSurface()
        .navigationTitle("收藏详情")
        .confirmationDialog("删除这份收藏？", isPresented: $confirmDelete) {
            Button("删除", role: .destructive) { Task {
                if await store.deleteFavorite(item.snapshot.id) { dismiss() }
                else { model.showDeleteFailure() }
            } }
        }
        .task(id: opening) {
            guard let attachment = opening else { return }
            defer { opening = nil }
            await model.open(attachment, favoriteID: item.snapshot.id) { attachment, favoriteID in
                try await store.favoriteFile(attachment, in: favoriteID)
            }
        }
        .task(id: export) {
            guard let export else { return }
            defer { self.export = nil }
            exportFailure = nil
            do {
                let value = try await store.favoriteFile(export, in: item.snapshot.id)
                guard !Task.isCancelled, item.state == .saved else { await value.release(); return }
                shareLease = value
            } catch is CancellationError {} catch { exportFailure = ResourceFailure.message(error) }
        }
        .onChange(of: item.state) { _, state in
            if state != .saved {
                opening = nil
                export = nil
                shareLease = nil
                Task { await model.closePreview() }
            }
        }
        .sheet(item: $shareLease) { LocalMediaShareSheet(lease: $0) }
        .quickLookPreview(previewBinding)
    }

    private var previewBinding: Binding<URL?> {
        Binding(get: { model.previewURL }, set: { value in
            if value == nil { Task { await model.closePreview() } }
        })
    }
}
