import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

struct MessageSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: ConversationSearchStore
    let onSelect: (MessageSearchHit) -> Void
    @State private var profilePageID = UUID()

    static func highlightedBody(_ hit: MessageSearchHit) -> AttributedString {
        let text = hit.text
        guard let first = hit.matchRanges.first, let match = Range(first, in: text) else {
            return AttributedString(text)
        }
        // 搜索列表只展示两行。保留命中前少量同一行上下文，让长消息末尾也能直接定位。
        let contextStart = text.index(match.lowerBound, offsetBy: -12, limitedBy: text.startIndex) ?? text.startIndex
        let preceding = text[contextStart..<match.lowerBound]
        let start = preceding.lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? contextStart
        let end = text.index(match.lowerBound, offsetBy: MessageSearchRequest.previewCharacterCount, limitedBy: text.endIndex) ?? text.endIndex
        let window = NSRange(start..<end, in: text)
        let excerpt = String(text[start..<end])
        var result = AttributedString(excerpt)
        for range in hit.matchRanges {
            let overlap = NSIntersectionRange(window, range)
            guard overlap.length > 0 else { continue }
            let local = NSRange(location: overlap.location - window.location, length: overlap.length)
            if let characters = Range(local, in: excerpt), let displayRange = Range(characters, in: result) {
                result[displayRange].inlinePresentationIntent = .stronglyEmphasized
                result[displayRange].foregroundColor = VisualStyle.accent
            }
        }
        if start != text.startIndex { result = AttributedString("…") + result }
        if end != text.endIndex { result += AttributedString("…") }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Picker("内容类型", selection: $store.contentFilter) {
                    Text("全部文字").tag(MessageSearchContentFilter.all)
                    Text("所有媒体").tag(MessageSearchContentFilter.media)
                    Text("图片").tag(MessageSearchContentFilter.image)
                    Text("视频").tag(MessageSearchContentFilter.video)
                    Text("文件").tag(MessageSearchContentFilter.file)
                    Text("音频").tag(MessageSearchContentFilter.audio)
                    Text("链接").tag(MessageSearchContentFilter.link)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("im.message.search.content-filter")
                if store.senderFilter != nil {
                    HStack {
                        Text("已按成员筛选")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let key = store.senderPresentationKey { AuthorizedProfileNameView(key: key, placeholder: "选定成员").font(.footnote) }
                        else { Text("选定成员").font(.footnote) }
                        Spacer()
                        Button("清除") { store.clearSenderFilter() }
                            .accessibilityLabel("清除成员筛选")
                            .accessibilityIdentifier("im.message.search.clear-sender-filter")
                    }
                    .accessibilityElement(children: .contain)
                }
            }
            .padding()
            switch store.state {
            case .idle:
                ContentUnavailableView(
                    "搜索本地消息",
                    systemImage: "magnifyingglass",
                    description: Text("输入文本，或选择媒体类别浏览对应消息。")
                )
            case .indexing:
                ContentUnavailableView(
                    "正在建立搜索索引",
                    systemImage: "magnifyingglass.circle",
                    description: Text("完成后即可搜索历史消息。")
                )
            case .loading:
                Spacer()
                ProgressView("正在搜索…")
                Spacer()
            case .failed:
                ContentUnavailableView(
                    "无法搜索本地消息",
                    systemImage: "exclamationmark.triangle",
                    description: Text("请稍后重试。")
                )
            case .loaded:
                List {
                    if store.isCatchingUp {
                        Label("搜索索引正在追赶最新消息，最新内容可能暂未显示。", systemImage: "clock.arrow.circlepath")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("im.message.search.catching-up")
                    }
                    if store.hasNoResults {
                        ContentUnavailableView("没有匹配消息", systemImage: "text.magnifyingglass")
                    } else {
                        ForEach(store.hits) { hit in
                            Button {
                                onSelect(hit)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(Self.highlightedBody(hit))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Text(hit.createdAt, format: .dateTime.year().month().day().hour().minute())
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .accessibilityLabel(hit.text)
                            .accessibilityHint("打开这条消息所在的会话")
                            .accessibilityIdentifier("im.message.search.result.\(hit.messageID.rawValue)")
                            .contextMenu {
                                if store.senderFilter != hit.senderUserID {
                                    Button("只看此成员的消息", systemImage: "person.fill") {
                                        store.filterToSender(hit.senderUserID, in: hit.roomID)
                                    }
                                    .accessibilityIdentifier("im.message.search.filter-sender.\(hit.senderUserID.rawValue)")
                                }
                            }
                        }
                        if let failure = store.paginationFailure {
                            Label(failure == .invalidContinuation
                                  ? "后续结果暂不可用，请重新搜索。"
                                  : "未能加载更多，已保留当前结果。", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("im.message.search.pagination-error")
                            if failure == .invalidContinuation {
                                Button("重新搜索") { Task { await store.search() } }
                                    .accessibilityIdentifier("im.message.search.restart")
                            }
                        }
                        if store.canLoadMore {
                            Button("继续加载") { Task { await store.loadMore() } }
                                .disabled(store.isLoadingMore)
                                .accessibilityIdentifier("im.message.search.load-more")
                        }
                    }
                }
                .accessibilityIdentifier("im.message.search.results")
            }
        }
        .navigationTitle("搜索消息")
        .platformInlineNavigationTitle()
        .platformSearchable(text: $store.query, prompt: "搜索消息", alwaysVisible: true)
        .platformAutocapitalizationDisabled()
        .autocorrectionDisabled()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
        .task { await store.observeIndexState() }
        .task(id: store.senderContextGeneration) { await store.refreshSenderPresentationContext() }
        .task(id: [store.query, store.contentFilter.rawValue, store.senderFilter?.rawValue ?? ""].joined(separator: "|")) {
            await store.search()
        }
        .authorPresentationPage(context: .list(profilePageID))
    }
}
