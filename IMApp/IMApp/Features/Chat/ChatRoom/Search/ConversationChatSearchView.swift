import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

/// 会话内的聊天记录搜索与分类浏览页。
///
/// 从「会话设置 / 群聊设置」导航压栈进入，支持：
/// - 顶部原生搜索框实时检索（可叠加分类与成员筛选）
/// - 按分类浏览：图片与视频（按月缩略图网格）、文件、链接、音频、按成员查找
/// - 选中任意记录后直接回退聊天页并定位高亮原消息
struct ConversationChatSearchView: View {
    let detailStore: ConversationDetailStore
    let onSelectMessage: (MessageSearchHit) -> Void

    @State private var searchStore: ConversationSearchStore?
    @State private var initialized = false

    var body: some View {
        Group {
            if let searchStore {
                ConversationChatSearchContent(
                    detailStore: detailStore,
                    searchStore: searchStore,
                    onSelectMessage: onSelectMessage
                )
            } else if initialized {
                ContentUnavailableView(
                    "暂不支持消息搜索",
                    systemImage: "magnifyingglass",
                    description: Text("当前会话未启用本地搜索索引。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .pageSurface()
                .navigationTitle("搜索聊天记录")
                .platformInlineNavigationTitle()
            } else {
                ProgressView("正在准备搜索…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .pageSurface()
                    .navigationTitle("搜索聊天记录")
                    .platformInlineNavigationTitle()
            }
        }
        .task {
            if searchStore == nil {
                searchStore = detailStore.messageSearchStore()
            }
            initialized = true
        }
    }
}

// MARK: - Category & Helpers

private enum ChatSearchCategory: String, CaseIterable, Identifiable {
    case all
    case visualMedia
    case file
    case link
    case audio

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .visualMedia: "图片与视频"
        case .file: "文件"
        case .link: "链接"
        case .audio: "音频"
        }
    }

    var symbol: String {
        switch self {
        case .all: "text.magnifyingglass"
        case .visualMedia: "photo.on.rectangle.angled"
        case .file: "doc.text"
        case .link: "link"
        case .audio: "waveform"
        }
    }

    var contentFilter: MessageSearchContentFilter {
        switch self {
        case .all: .all
        case .visualMedia: .visualMedia
        case .file: .file
        case .link: .link
        case .audio: .audio
        }
    }

    init(filter: MessageSearchContentFilter) {
        switch filter {
        case .all: self = .all
        case .visualMedia, .image, .video, .media: self = .visualMedia
        case .file: self = .file
        case .link: self = .link
        case .audio: self = .audio
        }
    }
}

private struct ChatSearchMonthSection<Item: Identifiable>: Identifiable {
    let id: String
    let title: String
    let items: [Item]
}

private struct ChatSearchVisualMediaItem: Identifiable {
    let hit: MessageSearchHit
    let presentation: MediaPresentation
    let index: Int

    var id: String { "\(hit.messageID.rawValue):\(presentation.mediaID.rawValue):\(index)" }
}

@MainActor
private enum ChatSearchFormatting {
    private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月"
        return formatter
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    static func monthKey(for date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
    }

    static func monthTitle(for date: Date) -> String {
        monthFormatter.string(from: date)
    }

    static func formattedTimestamp(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return "昨天 " + date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            return date.formatted(.dateTime.month().day().hour().minute())
        }
        return date.formatted(.dateTime.year().month().day())
    }

    static func formattedBytes(_ count: Int64) -> String {
        guard count > 0 else { return "0 KB" }
        return byteFormatter.string(fromByteCount: count)
    }

    static func groupByMonth<Item: Identifiable>(
        _ items: [Item],
        date: (Item) -> Date
    ) -> [ChatSearchMonthSection<Item>] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var buckets: [String: [Item]] = [:]
        for item in items {
            let itemDate = date(item)
            let key = monthKey(for: itemDate)
            if buckets[key] == nil {
                order.append(key)
                titles[key] = monthTitle(for: itemDate)
            }
            buckets[key, default: []].append(item)
        }
        return order.compactMap { key in
            guard let sectionItems = buckets[key], !sectionItems.isEmpty else { return nil }
            return ChatSearchMonthSection(id: key, title: titles[key] ?? key, items: sectionItems)
        }
    }

    static func extractLinks(from hit: MessageSearchHit) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for entity in hit.entities where entity.kind == .link {
            if let url = entity.linkURL, seen.insert(url.absoluteString).inserted {
                result.append(url)
            }
        }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let nsText = hit.text as NSString
            let matches = detector.matches(in: hit.text, options: [], range: NSRange(location: 0, length: nsText.length))
            for match in matches {
                guard let url = match.url,
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      let host = url.host, !host.isEmpty else { continue }
                if seen.insert(url.absoluteString).inserted {
                    result.append(url)
                }
            }
        }
        return result
    }

    static func attachmentFallbackSummary(for presentations: [MediaPresentation]) -> String? {
        guard let first = presentations.first else { return nil }
        let suffix = presentations.count > 1 ? " 等 \(presentations.count) 项" : ""
        switch first.kind {
        case .image: return "[图片]" + suffix
        case .animatedImage: return "[动图]" + suffix
        case .video: return "[视频]" + suffix
        case .audio: return "[音频]" + suffix
        case .file:
            if let name = first.resourceDescriptor?.displayName.value, !name.isEmpty {
                return "[文件] \(name)" + suffix
            }
            return "[文件]" + suffix
        }
    }

    static func fileSymbolAndColor(for presentation: MediaPresentation) -> (String, Color) {
        let contentType = presentation.contentType.lowercased()
        let fileName = presentation.resourceDescriptor?.displayName.value.lowercased() ?? ""
        if contentType.contains("pdf") || fileName.hasSuffix(".pdf") {
            return ("doc.richtext", .red)
        }
        if contentType.contains("zip") || contentType.contains("archive")
            || fileName.hasSuffix(".zip") || fileName.hasSuffix(".rar") || fileName.hasSuffix(".7z") || fileName.hasSuffix(".tar.gz") {
            return ("doc.zipper", .purple)
        }
        if contentType.contains("spreadsheet") || contentType.contains("excel")
            || fileName.hasSuffix(".xls") || fileName.hasSuffix(".xlsx") || fileName.hasSuffix(".csv") {
            return ("tablecells", .green)
        }
        if contentType.contains("presentation") || contentType.contains("powerpoint")
            || fileName.hasSuffix(".ppt") || fileName.hasSuffix(".pptx") || fileName.hasSuffix(".key") {
            return ("rectangle.on.rectangle.angled", .orange)
        }
        if contentType.contains("word") || contentType.contains("text")
            || fileName.hasSuffix(".doc") || fileName.hasSuffix(".docx") || fileName.hasSuffix(".txt") || fileName.hasSuffix(".md") {
            return ("doc.text", .blue)
        }
        return ("doc", .orange)
    }
}

@MainActor
private final class ChatSearchThumbnailCache {
    private let cache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 120
        return cache
    }()

    func image(for mediaID: MediaID) -> PlatformImage? {
        cache.object(forKey: mediaID.rawValue as NSString)
    }

    func store(_ image: PlatformImage, for mediaID: MediaID) {
        cache.setObject(image, forKey: mediaID.rawValue as NSString)
    }
}

// MARK: - Main Content View

private struct ConversationChatSearchContent: View {
    let detailStore: ConversationDetailStore
    @Bindable var searchStore: ConversationSearchStore
    let onSelectMessage: (MessageSearchHit) -> Void

    @Environment(\.accountResourceLibrary) private var library
    @State private var selectedResource: ChatSearchVisualMediaItem?
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var profilePageID = UUID()
    @State private var isShowingSenderPicker = false
    @State private var thumbnailCache = ChatSearchThumbnailCache()

    private var roomID: RoomID? { try? RoomID(detailStore.roomID) }

    private var activeCategory: ChatSearchCategory {
        ChatSearchCategory(filter: searchStore.contentFilter)
    }

    private var secondaryText: Color {
        contrast == .increased ? .secondary : .primary.opacity(0.55)
    }

    private var searchTaskKey: String {
        [
            searchStore.query,
            searchStore.contentFilter.rawValue,
            searchStore.senderFilter?.rawValue ?? ""
        ].joined(separator: "|")
    }

    var body: some View {
        VStack(spacing: 0) {
            InlineSearchBar(
                text: $searchStore.query,
                prompt: searchPrompt,
                identifier: "im.message.search.query"
            )
            filterBar
            Divider()
            contentBody
        }
        .pageSurface()
        .navigationTitle("搜索聊天记录")
        .platformInlineNavigationTitle()
        .authorPresentationPage(context: .list(profilePageID))
        .task {
            if let roomID {
                await searchStore.loadConversationContext(for: roomID)
            }
        }
        .task { await searchStore.observeIndexState() }
        .task(id: searchStore.senderContextGeneration) {
            await searchStore.refreshSenderPresentationContext()
        }
        .task(id: searchTaskKey) {
            await searchStore.searchIfNeeded(debounce: !searchStore.query.isEmpty)
        }
        .sheet(item: $selectedResource) { selected in
            if let library {
                NavigationStack {
                    AccountResourceDetail(library: library,
                        key: .init(home: .room(selected.hit.roomID), mediaID: selected.presentation.mediaID),
                        preferredSource: .init(roomID: selected.hit.roomID, messageID: selected.hit.messageID),
                        openOnAppear: selected.presentation.kind != .image && selected.presentation.kind != .animatedImage)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { selectedResource = nil }
                            }
                            ToolbarItem(placement: .cancellationAction) {
                                Button("定位到消息") {
                                    selectedResource = nil
                                    onSelectMessage(selected.hit)
                                }
                            }
                        }
                }
            }
        }
        .sheet(isPresented: $isShowingSenderPicker) {
            ChatSearchSenderPickerSheet(
                detailStore: detailStore,
                currentActorUserID: searchStore.currentActorUserID,
                selectedSender: searchStore.senderFilter,
                onSelect: { userID in
                    if let userID {
                        searchStore.filterToSender(userID, in: roomID)
                    } else {
                        searchStore.clearSenderFilter()
                    }
                    isShowingSenderPicker = false
                }
            )
        }
    }

    private var searchPrompt: String {
        switch activeCategory {
        case .all: "搜索聊天记录"
        case .visualMedia: "在图片与视频消息中搜索文字"
        case .file: "在文件消息中搜索"
        case .link: "在链接消息中搜索"
        case .audio: "在音频消息中搜索"
        }
    }

    // MARK: - Top Filter Bar

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ChatSearchCategory.allCases) { category in
                    let selected = activeCategory == category
                    Button {
                        searchStore.contentFilter = category.contentFilter
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: category.symbol)
                                .font(.caption.weight(.medium))
                            Text(category.title)
                                .font(.subheadline.weight(selected ? .semibold : .regular))
                        }
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            selected ? VisualStyle.outgoing : VisualStyle.surface,
                            in: Capsule()
                        )
                        .overlay {
                            if !selected {
                                Capsule().strokeBorder(VisualStyle.separator)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("im.message.search.category.\(category.rawValue)")
                }

                senderFilterChip
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 10)
        }
        .accessibilityIdentifier("im.message.search.content-filter")
    }

    @ViewBuilder
    private var senderFilterChip: some View {
        if let senderID = searchStore.senderFilter {
            HStack(spacing: 6) {
                Button {
                    isShowingSenderPicker = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "person.fill")
                            .font(.caption)
                        if senderID == searchStore.currentActorUserID {
                            Text("我")
                                .font(.subheadline.weight(.semibold))
                        } else if let key = searchStore.senderPresentationKey {
                            AuthorizedProfileNameView(key: key, placeholder: "选定成员")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        } else {
                            Text("选定成员")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .foregroundStyle(Color.white)
                }
                .buttonStyle(.plain)

                Button {
                    searchStore.clearSenderFilter()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除成员筛选")
                .accessibilityIdentifier("im.message.search.clear-sender-filter")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.green.opacity(0.85), in: Capsule())
        } else {
            Button {
                isShowingSenderPicker = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: detailStore.isGroupConversation ? "person.2" : "person")
                        .font(.caption.weight(.medium))
                    Text(detailStore.isGroupConversation ? "群成员" : "按成员")
                        .font(.subheadline)
                }
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(VisualStyle.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(VisualStyle.separator) }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("im.message.search.pick-sender")
        }
    }

    // MARK: - Content Body

    @ViewBuilder
    private var contentBody: some View {
        switch searchStore.state {
        case .idle:
            ContentUnavailableView(
                "搜索聊天记录",
                systemImage: "magnifyingglass",
                description: Text("输入关键词搜索消息，或切换上方分类浏览内容。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .indexing:
            ContentUnavailableView(
                "正在建立搜索索引",
                systemImage: "magnifyingglass.circle",
                description: Text("完成后即可搜索与分类浏览历史消息。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loading:
            ProgressView("正在查找…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            ContentUnavailableView {
                Label("无法搜索聊天记录", systemImage: "exclamationmark.triangle")
            } description: {
                Text("请稍后重试。")
            } actions: {
                Button("重试") { Task { await searchStore.search(debounce: false) } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            loadedResultsView
        }
    }

    // MARK: - Loaded Results Dispatcher

    @ViewBuilder
    private var loadedResultsView: some View {
        if searchStore.hasNoResults {
            emptyResultsView
        } else if activeCategory == .visualMedia && searchStore.query.isEmpty {
            visualMediaGridView
        } else {
            categorizedListView
        }
    }

    private var emptyResultsView: some View {
        let title: String = {
            if !searchStore.query.isEmpty { return "没有匹配消息" }
            switch activeCategory {
            case .all: return "没有找到相关消息"
            case .visualMedia: return "暂无图片与视频"
            case .file: return "暂无文件记录"
            case .link: return "暂无分享链接"
            case .audio: return "暂无音频消息"
            }
        }()
        let description: String = {
            if !searchStore.query.isEmpty {
                return "试试更换关键词，或切换其他分类。"
            }
            if searchStore.senderFilter != nil {
                return "该成员在此分类下暂无本地消息记录。"
            }
            return "当前会话中尚未发现此分类的本地历史记录。"
        }()
        return ContentUnavailableView {
            Label(title, systemImage: activeCategory.symbol)
        } description: {
            Text(description)
        } actions: {
            if searchStore.senderFilter != nil || searchStore.contentFilter != .all {
                Button("重置筛选") {
                    searchStore.contentFilter = .all
                    searchStore.clearSenderFilter()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Visual Media Monthly Grid

    private var visualMediaGridView: some View {
        let tiles: [ChatSearchVisualMediaItem] = searchStore.hits.flatMap { hit -> [ChatSearchVisualMediaItem] in
            let visual = hit.mediaPresentations.enumerated().filter { _, presentation in
                presentation.kind == .image || presentation.kind == .animatedImage || presentation.kind == .video
            }
            return visual.map { index, presentation in
                ChatSearchVisualMediaItem(hit: hit, presentation: presentation, index: index)
            }
        }
        let sections = ChatSearchFormatting.groupByMonth(tiles, date: { $0.hit.createdAt })
        let columns: [GridItem] = {
            #if os(macOS)
            [GridItem(.adaptive(minimum: 112, maximum: 150), spacing: 4)]
            #else
            [
                GridItem(.flexible(), spacing: 3),
                GridItem(.flexible(), spacing: 3),
                GridItem(.flexible(), spacing: 3)
            ]
            #endif
        }()

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if searchStore.isCatchingUp {
                    catchingUpBanner
                        .padding(.horizontal, 16)
                }

                if tiles.isEmpty {
                    // Fallback if backend returned hits without decoded presentations (e.g. mock searcher in tests)
                    ForEach(searchStore.hits) { hit in
                        Button { onSelectMessage(hit) } label: {
                            ChatSearchMessageRow(
                                hit: hit,
                                authorKey: authorKey(for: hit),
                                isOutgoing: hit.senderUserID == searchStore.currentActorUserID,
                                secondaryText: secondaryText
                            )
                            .padding(.horizontal, 16)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("im.message.search.result.\(hit.messageID.rawValue)")
                    }
                } else {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(section.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(section.items.count) 项")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)

                            LazyVGrid(columns: columns, spacing: 3) {
                                ForEach(section.items) { item in
                                    Button {
                                        open(item)
                                    } label: {
                                        ChatSearchMediaGridTile(
                                            item: item,
                                            detailStore: detailStore,
                                            thumbnailCache: thumbnailCache
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(item.presentation.kind == .video ? "视频消息" : "图片消息")
                                    .accessibilityHint("打开附件，长按可定位到消息")
                                    .accessibilityIdentifier("im.message.search.result.\(item.hit.messageID.rawValue)")
                                    .contextMenu {
                                        Button("定位到聊天位置", systemImage: "arrow.uturn.left") {
                                            onSelectMessage(item.hit)
                                        }
                                        if searchStore.senderFilter != item.hit.senderUserID {
                                            Button("只看此成员的消息", systemImage: "person.fill") {
                                                searchStore.filterToSender(item.hit.senderUserID, in: item.hit.roomID)
                                            }
                                            .accessibilityIdentifier("im.message.search.filter-sender.\(item.hit.senderUserID.rawValue)")
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 3)
                        }
                    }
                }

                paginationFooter
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
            }
            .padding(.top, 12)
        }
        .platformScrollDismissesKeyboardImmediately()
        .accessibilityIdentifier("im.message.search.results")
    }

    // MARK: - Categorized List (Files / Links / Audio / Text)

    private var categorizedListView: some View {
        let shouldGroupByMonth = activeCategory != .all && searchStore.query.isEmpty
        return List {
            if searchStore.isCatchingUp {
                Section {
                    catchingUpBanner
                }
            }

            if shouldGroupByMonth {
                let sections = ChatSearchFormatting.groupByMonth(searchStore.hits, date: \.createdAt)
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.items) { hit in
                            resultRow(for: hit)
                        }
                    }
                }
            } else {
                Section {
                    ForEach(searchStore.hits) { hit in
                        resultRow(for: hit)
                    }
                } header: {
                    Text(resultsSummaryHeader)
                }
            }

            if searchStore.paginationFailure != nil || searchStore.canLoadMore {
                Section {
                    paginationFooter
                }
            }
        }
        .listStyle(.plain)
        .platformScrollDismissesKeyboardImmediately()
        .accessibilityIdentifier("im.message.search.results")
    }

    private var resultsSummaryHeader: String {
        let countText = "\(searchStore.hits.count)\(searchStore.canLoadMore ? "+" : "")"
        if !searchStore.query.isEmpty {
            return "「\(searchStore.query)」共找到 \(countText) 条相关记录"
        }
        return "共找到 \(countText) 条记录"
    }

    private func open(_ item: ChatSearchVisualMediaItem) {
        guard library != nil else { onSelectMessage(item.hit); return }
        selectedResource = item
    }

    private func matchingAttachments(_ hit: MessageSearchHit) -> [ChatSearchVisualMediaItem] {
        hit.mediaPresentations.enumerated().compactMap { index, item in
            if !hit.matchedAttachmentIDs.isEmpty && !hit.matchedAttachmentIDs.contains(item.mediaID) { return nil }
            switch activeCategory {
            case .file: guard item.kind == .file else { return nil }
            case .audio: guard item.kind == .audio else { return nil }
            case .visualMedia: guard [.image, .animatedImage, .video].contains(item.kind) else { return nil }
            case .all: guard hit.text.isEmpty || !hit.matchedAttachmentIDs.isEmpty else { return nil }
            case .link: return nil
            }
            return ChatSearchVisualMediaItem(hit: hit, presentation: item, index: index)
        }
    }

    @ViewBuilder
    private func resultRow(for hit: MessageSearchHit) -> some View {
        let key = authorKey(for: hit)
        let isOutgoing = hit.senderUserID == searchStore.currentActorUserID

        Group {
            let attachments = matchingAttachments(hit)
            if !attachments.isEmpty {
                VStack(spacing: 0) {
                    ForEach(attachments) { item in
                        if item.presentation.kind == .audio {
                            ChatSearchAudioRow(hit: hit, authorKey: key, isOutgoing: isOutgoing,
                                secondaryText: secondaryText, audioPresentation: item.presentation, onTap: { open(item) })
                        } else {
                            ChatSearchFileRow(hit: hit, authorKey: key, isOutgoing: isOutgoing,
                                secondaryText: secondaryText, filePresentation: item.presentation, onTap: { open(item) })
                        }
                    }
                }
            } else if activeCategory == .link {
                ChatSearchLinkRow(
                    hit: hit,
                    authorKey: key,
                    isOutgoing: isOutgoing,
                    secondaryText: secondaryText,
                    onTap: { onSelectMessage(hit) }
                )
            } else {
                Button {
                    onSelectMessage(hit)
                } label: {
                    ChatSearchMessageRow(
                        hit: hit,
                        authorKey: key,
                        isOutgoing: isOutgoing,
                        secondaryText: secondaryText
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .accessibilityIdentifier("im.message.search.result.\(hit.messageID.rawValue)")
        .contextMenu {
            Button("定位到聊天位置", systemImage: "arrow.uturn.left") {
                onSelectMessage(hit)
            }
            if searchStore.senderFilter != hit.senderUserID {
                Button("只看此成员的消息", systemImage: "person.fill") {
                    searchStore.filterToSender(hit.senderUserID, in: hit.roomID)
                }
                .accessibilityIdentifier("im.message.search.filter-sender.\(hit.senderUserID.rawValue)")
            }
        }
    }

    private func authorKey(for hit: MessageSearchHit) -> ProfileViewLookupKey? {
        if let room = roomID, let context = searchStore.roomContexts[room] {
            return context.authorKey(
                for: hit.senderUserID,
                in: hit.roomID,
                actorUserID: searchStore.currentActorUserID
            )
        }
        if detailStore.isGroupConversation {
            return detailStore.groupManagement.groupPresentationKey(for: hit.senderUserID)
        }
        if let peerKey = detailStore.presentationKey, peerKey.userID == hit.senderUserID {
            return peerKey
        }
        return nil
    }

    private var catchingUpBanner: some View {
        Label("搜索索引正在追赶最新消息，最新内容可能暂未显示。", systemImage: "clock.arrow.circlepath")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("im.message.search.catching-up")
    }

    @ViewBuilder
    private var paginationFooter: some View {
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
                .accessibilityIdentifier("im.message.search.pagination-error")

                if failure == .invalidContinuation {
                    Button("重新搜索") { Task { await searchStore.search(debounce: false) } }
                        .font(.footnote)
                        .accessibilityIdentifier("im.message.search.restart")
                }
            }
            .padding(.vertical, 6)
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
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .disabled(searchStore.isLoadingMore)
            .accessibilityIdentifier("im.message.search.load-more")
        }
    }
}

// MARK: - Media Grid Tile

private struct ChatSearchMediaGridTile: View {
    let item: ChatSearchVisualMediaItem
    let detailStore: ConversationDetailStore
    let thumbnailCache: ChatSearchThumbnailCache

    @State private var thumbnail: PlatformImage?
    @State private var didAttemptLoad = false

    private var isVideo: Bool { item.presentation.kind == .video }
    private var isAnimated: Bool { item.presentation.kind == .animatedImage }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let thumbnail {
                    Image(platformImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(VisualStyle.surface)
                        Image(systemName: isVideo ? "video.fill" : "photo")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .overlay(alignment: .bottomLeading) {
                if isVideo {
                    HStack(spacing: 4) {
                        Image(systemName: "video.fill")
                            .font(.caption2)
                        Text(
                            MediaDurationFormatting.formatted(item.presentation.resourceDescriptor?.durationMilliseconds)
                                ?? ChatSearchFormatting.formattedBytes(item.presentation.byteCount)
                        )
                            .font(.caption2.weight(.medium))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.62), in: Capsule())
                    .padding(6)
                } else if isAnimated {
                    Text("GIF")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.62), in: Capsule())
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            .task(id: item.presentation.mediaID) {
                if let cached = thumbnailCache.image(for: item.presentation.mediaID) {
                    thumbnail = cached
                    return
                }
                guard !didAttemptLoad else { return }
                didAttemptLoad = true
                if let loaded = await detailStore.loadSearchMediaThumbnail(
                    mediaID: item.presentation.mediaID,
                    messageID: item.hit.messageID
                ) {
                    thumbnailCache.store(loaded, for: item.presentation.mediaID)
                    thumbnail = loaded
                }
            }
    }
}

// MARK: - Result Rows

private struct ChatSearchMessageRow: View {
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
                    Text(ChatSearchFormatting.formattedTimestamp(hit.createdAt))
                        .font(.caption)
                        .foregroundStyle(secondaryText)
                }
                if !hit.text.isEmpty {
                    Text(MessageSearchView.highlightedBody(hit))
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                } else if let summary = ChatSearchFormatting.attachmentFallbackSummary(for: hit.mediaPresentations) {
                    Text(summary)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

private struct ChatSearchFileRow: View {
    let hit: MessageSearchHit
    let authorKey: ProfileViewLookupKey?
    let isOutgoing: Bool
    let secondaryText: Color
    let filePresentation: MediaPresentation?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 12) {
                let icon = filePresentation.map(ChatSearchFormatting.fileSymbolAndColor) ?? ("doc", .orange)
                Image(systemName: icon.0)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(icon.1)
                    .frame(width: 44, height: 44)
                    .background(icon.1.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(filePresentation?.resourceDescriptor?.displayName.value ?? (hit.text.isEmpty ? "文件附件" : hit.text))
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    if !hit.text.isEmpty && filePresentation?.resourceDescriptor?.displayName.value != nil {
                        Text(MessageSearchView.highlightedBody(hit))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    HStack(spacing: 6) {
                        if let filePresentation {
                            Text(ChatSearchFormatting.formattedBytes(filePresentation.byteCount))
                            Text("·")
                        }
                        senderNameText
                        Spacer(minLength: 4)
                        Text(ChatSearchFormatting.formattedTimestamp(hit.createdAt))
                    }
                    .font(.caption)
                    .foregroundStyle(secondaryText)
                }
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var senderNameText: some View {
        if isOutgoing {
            Text("我")
        } else if let authorKey {
            AuthorizedProfileNameView(key: authorKey, placeholder: "成员")
                .lineLimit(1)
        } else {
            Text("成员")
        }
    }
}

private struct ChatSearchLinkRow: View {
    let hit: MessageSearchHit
    let authorKey: ProfileViewLookupKey?
    let isOutgoing: Bool
    let secondaryText: Color
    let onTap: () -> Void

    private var links: [URL] {
        ChatSearchFormatting.extractLinks(from: hit)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onTap) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "link")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(.indigo)
                        .frame(width: 44, height: 44)
                        .background(Color.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 4) {
                        if let primaryURL = links.first {
                            Text(primaryURL.host ?? primaryURL.absoluteString)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(primaryURL.absoluteString)
                                .font(.caption)
                                .foregroundStyle(.indigo)
                                .lineLimit(1)
                        }
                        if !hit.text.isEmpty {
                            Text(MessageSearchView.highlightedBody(hit))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        HStack(spacing: 6) {
                            if isOutgoing {
                                Text("我")
                            } else if let authorKey {
                                AuthorizedProfileNameView(key: authorKey, placeholder: "成员")
                                    .lineLimit(1)
                            } else {
                                Text("成员")
                            }
                            if links.count > 1 {
                                Text("· 共 \(links.count) 个链接")
                            }
                            Spacer(minLength: 4)
                            Text(ChatSearchFormatting.formattedTimestamp(hit.createdAt))
                        }
                        .font(.caption)
                        .foregroundStyle(secondaryText)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let primaryURL = links.first {
                Link(destination: primaryURL) {
                    Image(systemName: "safari")
                        .font(.body)
                        .foregroundStyle(.indigo)
                        .frame(width: 34, height: 34)
                        .background(Color.indigo.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("在浏览器中打开链接")
            }
        }
        .padding(.vertical, 10)
    }
}

private struct ChatSearchAudioRow: View {
    let hit: MessageSearchHit
    let authorKey: ProfileViewLookupKey?
    let isOutgoing: Bool
    let secondaryText: Color
    let audioPresentation: MediaPresentation?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "waveform")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.teal)
                    .frame(width: 44, height: 44)
                    .background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(audioPresentation?.resourceDescriptor?.displayName.value ?? "语音 / 音频消息")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if !hit.text.isEmpty {
                        Text(MessageSearchView.highlightedBody(hit))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    HStack(spacing: 6) {
                        if let audioPresentation {
                            Text(ChatSearchFormatting.formattedBytes(audioPresentation.byteCount))
                            Text("·")
                        }
                        if isOutgoing {
                            Text("我")
                        } else if let authorKey {
                            AuthorizedProfileNameView(key: authorKey, placeholder: "成员")
                                .lineLimit(1)
                        } else {
                            Text("成员")
                        }
                        Spacer(minLength: 4)
                        Text(ChatSearchFormatting.formattedTimestamp(hit.createdAt))
                    }
                    .font(.caption)
                    .foregroundStyle(secondaryText)
                }
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Sender Picker Sheet

private struct ChatSearchSenderPickerSheet: View {
    let detailStore: ConversationDetailStore
    let currentActorUserID: UserID?
    let selectedSender: UserID?
    let onSelect: (UserID?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pickerPath = NavigationPath()
    @State private var profilePageID = UUID()

    var body: some View {
        NavigationStack(path: $pickerPath) {
            PlatformGroupedList {
                Section {
                    Button {
                        onSelect(nil)
                    } label: {
                        HStack {
                            Label("全部成员", systemImage: "person.2")
                                .foregroundStyle(.primary)
                            Spacer()
                            if selectedSender == nil {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(VisualStyle.accent)
                            }
                        }
                    }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .accessibilityIdentifier("im.message.search.sender-picker.all")
                }

                if detailStore.isGroupConversation {
                    groupMembersSection
                } else {
                    directParticipantsSection
                }
            }
            .groupedPageSurface()
            .navigationTitle(detailStore.isGroupConversation ? "按群成员查找" : "按发送者查找")
            .platformInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .authorPresentationPage(context: .list(profilePageID))
            .task {
                if detailStore.isGroupConversation && detailStore.groupManagement.groupMembers.isEmpty {
                    await detailStore.groupManagement.loadGroupMembers()
                }
            }
        }
    }

    @ViewBuilder
    private var groupMembersSection: some View {
        Section("群成员") {
            if detailStore.groupManagement.isLoadingGroupMembers && detailStore.groupManagement.groupMembers.isEmpty {
                ProgressView("正在读取群成员…")
            } else if detailStore.groupManagement.groupMembers.isEmpty {
                Text("暂无可筛选的群成员")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(detailStore.groupManagement.groupMembers) { member in
                    if let userID = try? UserID(member.id) {
                        Button {
                            onSelect(userID)
                        } label: {
                            HStack(spacing: 12) {
                                if let key = detailStore.groupManagement.groupPresentationKey(for: userID) {
                                    ProfilePresentationView(key: key, size: 36) { profile in
                                        HStack(spacing: 12) {
                                            ProfileAvatar(user: profile, size: 36)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(userID == currentActorUserID ? "我" : (profile.name ?? "群成员"))
                                                    .foregroundStyle(.primary)
                                                if let roleTitle = roleLabel(member.role) {
                                                    Text(roleTitle)
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    AvatarPlaceholder(size: 36)
                                    Text(userID == currentActorUserID ? "我" : "群成员")
                                        .foregroundStyle(.primary)
                                }
                                Spacer()
                                if selectedSender == userID {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(VisualStyle.accent)
                                }
                            }
                        }
                        .buttonStyle(PlatformListRowButtonStyle())
                        .accessibilityIdentifier("im.message.search.sender-picker.\(userID.rawValue)")
                    }
                }
                if detailStore.groupManagement.canLoadMoreGroupMembers {
                    Button("加载更多成员") {
                        Task { await detailStore.groupManagement.loadGroupMembers(reset: false) }
                    }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .disabled(detailStore.groupManagement.isLoadingGroupMembers)
                }
            }
        }
    }

    @ViewBuilder
    private var directParticipantsSection: some View {
        Section("会话成员") {
            if let actor = currentActorUserID {
                Button {
                    onSelect(actor)
                } label: {
                    HStack(spacing: 12) {
                        AvatarPlaceholder(title: "我", size: 36)
                        Text("我")
                            .foregroundStyle(.primary)
                        Spacer()
                        if selectedSender == actor {
                            Image(systemName: "checkmark")
                                .foregroundStyle(VisualStyle.accent)
                        }
                    }
                }
                .buttonStyle(PlatformListRowButtonStyle())
                .accessibilityIdentifier("im.message.search.sender-picker.self")
            }
            if let peerKey = detailStore.presentationKey {
                Button {
                    onSelect(peerKey.userID)
                } label: {
                    HStack(spacing: 12) {
                        ProfilePresentationView(key: peerKey, size: 36) { profile in
                            HStack(spacing: 12) {
                                ProfileAvatar(user: profile, size: 36)
                                Text(profile.name ?? "对方")
                                    .foregroundStyle(.primary)
                            }
                        }
                        Spacer()
                        if selectedSender == peerKey.userID {
                            Image(systemName: "checkmark")
                                .foregroundStyle(VisualStyle.accent)
                        }
                    }
                }
                .buttonStyle(PlatformListRowButtonStyle())
                .accessibilityIdentifier("im.message.search.sender-picker.peer")
            }
        }
    }

    private func roleLabel(_ role: String) -> String? {
        switch role.lowercased() {
        case "owner": "群主"
        case "admin": "管理员"
        default: nil
        }
    }
}
