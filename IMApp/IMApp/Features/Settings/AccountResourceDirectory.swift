import Foundation
import IMClientKit
import IMCore
import SwiftUI

struct AccountResourceDirectory: View {
    let library: AccountResourceLibrary
    var room: RoomID? = nil
    @State private var filter = Filter()
    @State private var cursors: [ResourceDirectoryCursor] = []
    @State private var page: ResourceDirectoryPage?
    @State private var retry = UUID()
    @State private var stale = false
    @State private var remote = RemoteState.new
    @State private var syncRequest: UUID?
    @State private var syncing = false

    private struct Filter: Equatable {
        var category: ResourceCategory = .all
        var text = ""
        var retainedOnly = false
    }
    private enum RemoteState { case new, more, done, failed }

    var body: some View {
        PlatformGroupedList {
            Section {
                Picker("类型", selection: $filter.category) {
                    ForEach(ResourceCategory.allCases, id: \.self) { Text($0.displayTitle).tag($0) }
                }.pickerStyle(.segmented)
                Toggle("仅本机保留", isOn: $filter.retainedOnly)
                if room != nil {
                    Button {
                        syncRequest = UUID()
                    } label: {
                        if syncing { ProgressView("正在同步聊天文件") }
                        else { Label(remoteTitle, systemImage: "arrow.triangle.2.circlepath") }
                    }
                    .buttonStyle(.borderless)
                    .disabled(syncing)
                }
            } footer: {
                Text(remote == .failed ? "同步失败，仍可查看本机已索引的文件。" : "显示本机已索引的文件。搜索按文件名匹配。")
            }
            if stale {
                Text("目录未更新，重新读取后可继续操作。").font(.footnote)
                Button("重新读取") { retry = UUID() }
            }
            if let page {
                if page.isIndexing { ProgressView("正在建立本机索引") }
                if page.entries.isEmpty {
                    ContentUnavailableView("没有匹配的文件", systemImage: "doc.text.magnifyingglass")
                }
                ForEach(page.entries, id: \.descriptor.key) { entry in
                    NavigationLink {
                        AccountResourceDetail(library: library, key: entry.descriptor.key)
                    } label: {
                        ResourceDirectoryRow(library: library, entry: entry)
                    }
                    .disabled(stale)
                }
                if let next = page.nextCursor {
                    Button("下一页") { cursors.append(next); pageChanged() }.disabled(stale)
                }
            } else if !stale { ProgressView("正在读取目录") }
            if !cursors.isEmpty {
                Button("上一页") { cursors.removeLast(); pageChanged() }
            }
        }
        .groupedPageSurface()
        .navigationTitle(room == nil ? "浏览文件" : "聊天文件")
        .platformInlineNavigationTitle()
        .searchable(text: $filter.text, prompt: "搜索文件名")
        .onChange(of: filter) { previous, current in
            if previous.category != current.category {
                remote = .new
                syncRequest = nil
                syncing = false
            }
            cursors.removeAll()
            pageChanged()
        }
        .task(id: retry) { await observe() }
        .task(id: syncRequest) {
            guard let id = syncRequest, let room else { return }
            syncing = true
            defer { if syncRequest == id { syncing = false } }
            do {
                let response = try await library.center.synchronize(roomID: room,
                    query: .init(category: filter.category), using: library.reader,
                    restart: remote == .new || remote == .done)
                try Task.checkCancellation()
                remote = response?.nextCursor == nil ? .done : .more
            } catch is CancellationError {} catch { if syncRequest == id { remote = .failed } }
        }
    }

    private var remoteTitle: String {
        switch remote {
        case .new: "同步本会话文件"
        case .more: "同步更早的文件"
        case .done: "刷新聊天文件"
        case .failed: "重试同步"
        }
    }

    private func pageChanged() {
        page = nil
        retry = UUID()
        stale = false
    }

    private func observe() async {
        do {
            let query = try ResourceDirectoryQuery(roomID: room, category: filter.category,
                search: filter.text.trimmingCharacters(in: .whitespacesAndNewlines),
                retainedOnly: filter.retainedOnly, before: cursors.last)
            if !query.search.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
            for await result in try await library.center.snapshots(for: query) {
                try Task.checkCancellation()
                switch result {
                case .available(let value): page = value; stale = false
                case .unavailable(let previous): page = previous ?? page; stale = true
                }
            }
        } catch is CancellationError {} catch { stale = true }
    }
}

private struct ResourceDirectoryRow: View {
    let library: AccountResourceLibrary
    let entry: ResourceDirectoryEntry

    private var status: String {
        switch entry.localState {
        case .available: entry.isRetained ? "已保留" : "已在本机"
        case .invalid: "需重新下载"
        case .needsDownload: entry.isRetained ? "待保留" : "可下载"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ResourceDirectoryThumbnail(library: library, entry: entry)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.descriptor.displayName.value)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text("\(ResourceDisplay.bytes(entry.descriptor.byteCount)) · \(status)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct ResourceDirectoryThumbnail: View {
    let library: AccountResourceLibrary
    let entry: ResourceDirectoryEntry
    @Environment(\.mediaThumbnailCache) private var thumbnailCache
    @State private var thumbnail: PlatformImage?

    private var isVisualMedia: Bool {
        [.image, .animatedImage, .video].contains(entry.descriptor.kind)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    var body: some View {
        ZStack {
            shape.fill(isVisualMedia ? Color.secondary.opacity(0.12) : VisualStyle.accent.opacity(0.10))
            if let thumbnail {
                Image(platformImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipped()
            } else {
                Image(systemName: ResourceDisplay.symbol(entry.descriptor.kind))
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(isVisualMedia ? Color.secondary : VisualStyle.accent)
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(shape)
        .overlay(alignment: .bottomTrailing) {
            if entry.descriptor.kind == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(.black.opacity(0.65), in: Circle())
                    .padding(3)
            }
        }
        .accessibilityHidden(true)
        .task(id: entry.descriptor.key) {
            guard isVisualMedia, let thumbnailCache else { return }
            do {
                guard let detail = try await library.center.details(for: entry.descriptor.key),
                      let source = detail.sources.first else { return }
                let file = try await library.downloader.displayImage(
                    .init(mediaID: entry.descriptor.key.mediaID),
                    message: source.location,
                    size: .thumbnail,
                    kind: entry.descriptor.kind,
                    byteCount: entry.descriptor.byteCount
                )
                try Task.checkCancellation()
                let lease = try await file.borrowFile()
                defer { Task { await lease.release() } }
                let decoded = await thumbnailCache.thumbnail(fileURL: lease.fileURL, maximumPixelSize: 160)
                guard !Task.isCancelled else { return }
                thumbnail = decoded?.image
            } catch {
                // 保持图标占位，不打断目录浏览。
            }
        }
    }
}

struct AccountResourceDetail: View {
    let library: AccountResourceLibrary
    let key: ResourceKey
    var preferredSource: MediaMessageLocation? = nil
    var openOnAppear = false
    @Environment(\.userInteractionContext) private var context
    @Environment(\.mediaThumbnailCache) private var thumbnailCache
    @State private var detail: ResourceDetailSnapshot?
    @State private var stale = false
    @State private var needsAuthorization = false
    @State private var feedback: String?
    @State private var command: Command?
    @State private var started = false
    @State private var preview: ResourcePresentation?
    @State private var streaming = false
    @State private var plan: ResourceCleanupPlan?
    @State private var generation = UUID()
    @State private var hero: PlatformImage?
    @State private var transfer: ManagedResourceTransfer?
    @State private var moreSources: [ResourceMessageSource] = []
    @State private var nextSource: ResourceSourceCursor?

    private enum Command: Equatable { case open, keep, unkeep, download, cleanup, sources }
    private var original: ResourceVariantSnapshot? {
        detail?.variants.first { $0.descriptor.key.rendition == .original }
    }
    private var hasOriginal: Bool {
        if case .available = original?.localState { return true }
        return false
    }
    private var localStatus: String {
        if hasOriginal && needsAuthorization { return "已在本机，联网后验证" }
        if hasOriginal { return original?.isRetained == true ? "已保留" : "已下载" }
        return original?.isRetained == true ? "待保留" : "可下载"
    }
    private var source: ResourceMessageSource? {
        if let preferredSource { return detail?.sources.first { $0.location == preferredSource } }
        return detail?.sources.first
    }

    var body: some View {
        PlatformGroupedList {
            if let detail {
                Section {
                    if let hero {
                        Image(platformImage: hero).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 280)
                    }
                    Label(detail.descriptor.displayName.value, systemImage: ResourceDisplay.symbol(detail.descriptor.kind))
                        .font(.headline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    LabeledContent("大小", value: ResourceDisplay.bytes(detail.descriptor.byteCount))
                    LabeledContent("本机状态", value: localStatus)
                    if let transfer {
                        ResourceTransferStatusView(transfer: transfer)
                        ResourceTransferControls(center: library.center, transfer: transfer).id(transfer.id)
                    }
                }
                Section {
                    if command != nil { ProgressView("正在处理") }
                    if source != nil {
                        if !hasOriginal && [.audio, .video].contains(detail.descriptor.kind) {
                            Button("播放", systemImage: "play.circle") { streaming = true }
                        }
                        Button(hasOriginal ? "打开原件" : "下载并打开原件", systemImage: "doc.text.magnifyingglass") { command = .open }
                        if !hasOriginal && transfer == nil {
                            Button("下载到本机", systemImage: "arrow.down.circle") { command = .download }
                        }
                        if let original {
                            Button(original.isRetained ? "取消保留" : "保留在本机", systemImage: "pin") {
                                command = original.isRetained ? .unkeep : .keep
                            }
                        }
                    }
                    Button("清理本机副本", role: .destructive) { command = .cleanup }
                } footer: {
                    Text("保留的文件不会被自动清理。打开时优先使用本机文件，已撤回或下架的资源无法使用。")
                }
                .disabled(stale || command != nil)
                if preferredSource == nil {
                    Section("消息来源") {
                        ForEach(detail.sources + moreSources, id: \.self) { item in
                            Button {
                                context?.navigation.showConversation(roomID: item.location.roomID, messageID: item.location.messageID)
                            } label: {
                                Label(item.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? "定位到消息", systemImage: "bubble.left")
                            }
                            .disabled(context == nil)
                        }
                        if nextSource != nil { Button("更多来源") { command = .sources } }
                    }.disabled(stale || command != nil)
                }
            } else if feedback == nil { ProgressView("正在读取文件") }
            if let feedback { Text(feedback).font(.footnote) }
            if stale { Button("重新读取") { Task { await reload() } } }
        }
        .groupedPageSurface()
        .navigationTitle("文件详情")
        .platformInlineNavigationTitle()
        .task {
            let updates = await library.changes.updates(scopes: [.conversationTimeline, .conversationMetadata, .conversationDetails])
            await ProjectionRefreshObserver.run(updates) { _ in await reload() }
        }
        .task { await observeTransfers() }
        .task(id: command) {
            guard let command else { return }
            defer { if self.command == command { self.command = nil } }
            await perform(command)
        }
        .task(id: source) { await loadPreview() }
        .sheet(isPresented: $streaming) {
            if let source, let descriptor = detail?.descriptor {
                LocalMediaPlayerSheet(downloaded: nil, kind: descriptor.kind, contentType: descriptor.contentType,
                    accessibilityIdentifier: "im.resources.detail.player", onUnavailable: { _ in streaming = false },
                    localFile: { try await library.downloader.localFile(.init(mediaID: key.mediaID), message: source.location) },
                    stream: { try await library.downloader.playback(.init(mediaID: key.mediaID), message: source.location) },
                    onDownload: { command = .download })
            }
        }
        .sheet(item: $preview) { value in
            NavigationStack {
                ResourceQuickLook(presentation: value)
                    .navigationTitle(value.descriptor.displayName.value)
                    .platformInlineNavigationTitle()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { preview = nil } } }
            }
        }
        .alert("清理本机副本？", isPresented: cleanupBinding, presenting: plan) { value in
            Button("清理", role: .destructive) { Task { await clean(value) } }
            Button("取消", role: .cancel) {}
        } message: { value in
            Text("预计释放 \(ResourceDisplay.bytes(value.estimatedBytes))。正在使用或已保留的文件不会被删除。")
        }
    }

    private var cleanupBinding: Binding<Bool> {
        .init(get: { plan != nil }, set: { if !$0 { plan = nil } })
    }

    private func reload() async {
        let request = UUID()
        generation = request
        do {
            // A search result can refer to an older occurrence. Only the
            // selected message may authorize it, even for identical bytes.
            var value = try await library.center.details(for: key)
            if let preferredSource {
                while let page = value, !page.sources.contains(where: { $0.location == preferredSource }),
                      let cursor = page.nextSourceCursor {
                    try Task.checkCancellation()
                    guard request == generation else { return }
                    value = try await library.center.details(for: key, beforeSources: cursor)
                }
            }
            var needsValidation = false
            if let location = preferredSource ?? value?.sources.first?.location,
               let original = value?.variants.first(where: { $0.descriptor.key.rendition == .original }),
               case .available = original.localState {
                let presence = try await library.downloader.originalAvailability(.init(mediaID: key.mediaID), message: location)
                needsValidation = presence == .needsAuthorization
            }
            try Task.checkCancellation()
            guard request == generation else { return }
            needsAuthorization = needsValidation
            let wasStale = stale
            stale = false
            if wasStale { feedback = nil }
            detail = value
            nextSource = value?.nextSourceCursor
            moreSources = []
            if value == nil || source == nil {
                started = false
                hero = nil
                preview = nil
                streaming = false
                command = nil
                plan = nil
                feedback = "此文件已不可访问。"
                if preferredSource != nil { detail = nil }
            } else if !started {
                started = true
                feedback = nil
                if openOnAppear {
                    if !hasOriginal, let kind = value?.descriptor.kind, [.audio, .video].contains(kind) {
                        streaming = true
                    } else { command = .open }
                }
            }
        } catch is CancellationError {} catch {
            guard generation == request else { return }
            hero = nil
            preview = nil
            streaming = false
            command = nil
            plan = nil
            detail = nil
            stale = true
            feedback = "未能更新访问状态，请重新读取。"
        }
    }

    private func observeTransfers() async {
        do {
            for await result in try await library.center.transferSnapshots(for: .init(limit: 100)) {
                try Task.checkCancellation()
                if case .available(let page) = result {
                    let latest = page.entries.first { $0.resource == key && $0.purpose == .download && $0.group != .finished }
                    let hadTransfer = transfer != nil
                    transfer = latest
                    if hadTransfer && transfer == nil { await reload() }
                }
            }
        } catch is CancellationError {} catch { feedback = ResourceFailure.message(error) }
    }

    private func loadPreview() async {
        guard let source, let descriptor = detail?.descriptor, [.video, .image, .animatedImage].contains(descriptor.kind),
              let thumbnailCache else { return }
        do {
            let file = try await library.downloader.displayImage(.init(mediaID: key.mediaID), message: source.location, size: .large,
                kind: descriptor.kind, byteCount: descriptor.byteCount)
            let lease = try await file.borrowFile()
            let image = await thumbnailCache.thumbnail(fileURL: lease.fileURL, maximumPixelSize: 1280)
            await lease.release()
            try Task.checkCancellation()
            guard self.source == source else { return }
            hero = image?.image
        } catch is CancellationError {} catch {
            if self.source == source { hero = nil }
        }
    }

    private func clean(_ plan: ResourceCleanupPlan) async {
        do {
            let result = try await library.center.commitCleanup(plan)
            feedback = "已释放 \(ResourceDisplay.bytes(result.releasedBytes))，跳过 \(result.skippedCount) 项，失败 \(result.failedCount) 项。"
            await reload()
        } catch is CancellationError {} catch { feedback = ResourceFailure.message(error) }
    }

    private func perform(_ action: Command) async {
        guard let detail, !stale else { return }
        let descriptor = detail.descriptor
        feedback = nil
        do {
            if action == .cleanup {
                let selection = try await library.center.planCleanup(resources: [key])
                try Task.checkCancellation()
                if selection.plan.fileIDs.isEmpty {
                    feedback = "暂无可清理的副本。保留或使用中的文件会跳过。"
                } else { plan = selection.plan }
                return
            }
            if action == .sources {
                guard let nextSource, let page = try await library.center.details(for: key, beforeSources: nextSource) else { return }
                try Task.checkCancellation()
                guard nextSource == self.nextSource else { return }
                moreSources += page.sources
                self.nextSource = page.nextSourceCursor
                return
            }
            guard let source, try await library.center.containsSource(source, for: key) else { throw ResourceStorageError.unavailable }
            guard !Task.isCancelled else { return }
            if action == .keep || action == .unkeep {
                try await library.center.setRetained(action == .keep, variant: .init(resource: key))
            }
            if action == .download || (action == .keep && !hasOriginal) {
                _ = try await library.center.prepareMessageDownload(mediaID: key.mediaID, message: source.location)
            } else if action == .open {
                let file = try await library.downloader.download(.init(mediaID: key.mediaID), message: source.location)
                try Task.checkCancellation()
                let lease = try await LocalMediaShareSheet.prepareLease(file.borrowFile(), kind: descriptor.kind,
                    contentType: descriptor.contentType, displayName: descriptor.displayName)
                guard !Task.isCancelled, self.source == source, !stale else { await lease.release(); return }
                preview = .init(purpose: .preview, descriptor: descriptor, lease: lease)
            }
            await reload()
        } catch is CancellationError {} catch {
            if ResourceFailure.deniesAccess(error) {
                generation = UUID()
                hero = nil
                preview = nil
                streaming = false
                self.detail = nil
                stale = true
            }
            feedback = ResourceFailure.message(error)
        }
    }
}
