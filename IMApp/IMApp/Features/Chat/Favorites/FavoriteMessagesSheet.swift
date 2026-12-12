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
                    let visualAttachments = item.snapshot.attachments.filter {
                        let kind = MediaPresentation.kind(forContentType: $0.contentType)
                        return kind == .image || kind == .animatedImage
                    }
                    let summaryText: String = {
                        if !item.snapshot.text.isEmpty { return item.snapshot.text }
                        let names = item.snapshot.attachments.map(\.name).joined(separator: "、")
                        return names.isEmpty ? "附件消息" : names
                    }()
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.snapshot.sourceName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(summaryText)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            FavoriteStatus(item: item)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if item.state == .saved, let firstImage = visualAttachments.first {
                            FavoriteAttachmentThumbnail(
                                store: store,
                                favoriteID: item.snapshot.id,
                                attachment: firstImage,
                                extraCount: max(0, visualAttachments.count - 1),
                                size: 56
                            )
                        }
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
        HStack(spacing: 6) {
            Text(Date(timeIntervalSince1970: Double(item.snapshot.savedAtMS) / 1000),
                 format: .dateTime.year().month().day().hour().minute())
                .lineLimit(1)
            switch item.state {
            case .pending: Text("待同步").lineLimit(1)
            case .failed: Text("未能收藏，原消息已变化、不可读取或内容过大").lineLimit(1)
            case .saved: EmptyView()
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

private struct FavoriteAttachmentThumbnail: View {
    let store: ConversationListStore
    let favoriteID: UUID
    let attachment: FavoriteAttachment
    var extraCount: Int = 0
    var size: CGFloat = 56
    @State private var image: PlatformImage?

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
    }

    var body: some View {
        ZStack {
            shape.fill(Color.secondary.opacity(0.12))
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: size * 0.34, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(alignment: .bottomTrailing) {
            if extraCount > 0 {
                Text("+\(extraCount)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: Capsule())
                    .padding(4)
            }
        }
        .accessibilityHidden(true)
        .task(id: "\(favoriteID.uuidString):\(attachment.mediaID.rawValue)") {
            image = await store.favoriteImageThumbnail(
                attachment,
                in: favoriteID,
                maximumPixelSize: max(160, Int((size * 3).rounded()))
            )
        }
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
    @State private var model = FavoriteDetailModel()
    @State private var confirmDelete = false

    var body: some View {
        PlatformGroupedList {
            Section {
                Text(item.snapshot.senderName).font(.headline).lineLimit(1)
                Text(item.snapshot.sourceName).lineLimit(1)
                Text(Date(timeIntervalSince1970: Double(item.snapshot.messageTimeMS) / 1000), format: .dateTime)
                    .lineLimit(1)
                FavoriteStatus(item: item)
            }
            if let reply = item.snapshot.replyPreview, !reply.isEmpty {
                Label(reply, systemImage: "arrowshape.turn.up.left")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !item.snapshot.text.isEmpty {
                RichMessageText(text: item.snapshot.text, entities: item.snapshot.entities)
                    .textSelection(.enabled)
            }
            if !item.snapshot.attachments.isEmpty {
                Section("附件") {
                    ForEach(item.snapshot.attachments, id: \.mediaID) { attachment in
                        let kind = MediaPresentation.kind(forContentType: attachment.contentType)
                        HStack(spacing: 12) {
                            Button { opening = attachment } label: {
                                HStack(spacing: 12) {
                                    if item.state == .saved, kind == .image || kind == .animatedImage {
                                        FavoriteAttachmentThumbnail(
                                            store: store,
                                            favoriteID: item.snapshot.id,
                                            attachment: attachment,
                                            size: 48
                                        )
                                    } else {
                                        Image(systemName: ResourceDisplay.symbol(kind))
                                            .font(.system(size: 18, weight: .semibold))
                                            .foregroundStyle(VisualStyle.accent)
                                            .frame(width: 48, height: 48)
                                            .background(VisualStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(attachment.name)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                            .truncationMode(.middle)
                                        Text(ResourceDisplay.bytes(attachment.byteCount))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .buttonStyle(.borderless)
                            Spacer()
                        }
                        .disabled(item.state != .saved || opening != nil)
                    }
                    if opening != nil { ProgressView("正在读取附件") }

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
        .onChange(of: item.state) { _, state in
            if state != .saved {
                opening = nil
                Task { await model.closePreview() }
            }
        }
        .quickLookPreview(previewBinding)
    }

    private var previewBinding: Binding<URL?> {
        Binding(get: { model.previewURL }, set: { value in
            if value == nil { Task { await model.closePreview() } }
        })
    }
}
