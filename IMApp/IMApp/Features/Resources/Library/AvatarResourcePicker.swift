import IMClientKit
import IMCore
import SwiftUI

/// A source selection is descriptive context, never an access grant.
struct AvatarResourceSelection: Equatable, Sendable {
    let key: ResourceKey
    let source: ResourceMessageSource
    let displayName: String
    var importSource: ResourceImportSource { .message(location: source.location, mediaID: key.mediaID, variantID: nil) }
}

extension ResourceManagementService {
    func avatarSelection(for key: ResourceKey) async throws -> AvatarResourceSelection {
        guard let detail = try await center.details(for: key), detail.descriptor.state == .ready,
              ["image/jpeg", "image/png"].contains(detail.descriptor.contentType),
              detail.descriptor.byteCount <= 50 * 1_024 * 1_024,
              let source = detail.sources.first,
              try await center.containsSource(source, for: key) else { throw ResourceStorageError.unavailable }
        try Task.checkCancellation()
        return .init(key: key, source: source, displayName: detail.descriptor.displayName.value)
    }
}

struct AvatarResourcePicker: View {
    @State private var avatarPickerPath = NavigationPath()

    @State private var library: ResourceLibraryStore
    @State private var selection: ResourceKey?
    @State private var feedback: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let choose: @MainActor (AvatarResourceSelection) -> Void
    init(service: ResourceManagementService, choose: @escaping @MainActor (AvatarResourceSelection) -> Void) {
        let store = ResourceLibraryStore(room: nil, service: service)
        store.category = .image
        _library = State(initialValue: store); self.choose = choose
    }
    var body: some View {
        NavigationStack(path: $avatarPickerPath) {
            List {
                Section {
                    if let page = library.content.page {
                        let entries = page.entries.filter { $0.descriptor.state == .ready && ["image/jpeg", "image/png"].contains($0.descriptor.contentType) && $0.descriptor.byteCount <= 50 * 1_024 * 1_024 }
                        if entries.isEmpty { Text("暂无可选图片，可以先在聊天中发送一张照片。").foregroundStyle(.secondary) }
                        LazyVGrid(columns: [.init(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 240 : 140))], spacing: 16) {
                            ForEach(entries, id: \.descriptor.key) { entry in
                                Button { selection = entry.descriptor.key } label: {
                                    ResourceMediaCell(entry: entry, service: library.service)
                                }.buttonStyle(.plain).disabled(selection != nil)
                                    .accessibilityLabel("选择头像图片：" + entry.descriptor.displayName.value)
                                    .accessibilityIdentifier("im.avatar.resources.item." + entry.descriptor.key.mediaID.rawValue)
                            }
                        }
                    } else if case .initial = library.content { ProgressView("正在加载图片…") }
                    if case .unavailable(_, let message) = library.content { Text(message).foregroundStyle(.secondary) }
                } header: { Text("聊天图片") }
                  footer: { Text("支持 50 MB 以内的 JPEG 和 PNG 图片。") }
                if library.pageNumber > 1 || library.content.page?.nextCursor != nil {
                    Section {
                        HStack {
                            Button("上一页") { library.previousPage() }.disabled(library.pageNumber == 1)
                            Spacer(); Text("第 \(library.pageNumber) 页"); Spacer()
                            Button("下一页") { library.nextPage() }.disabled(library.content.page?.nextCursor == nil)
                        }
                    }
                }
                if selection != nil { Section { ProgressView("正在选取图片…") } }
                if let feedback { Section { Text(feedback).foregroundStyle(.secondary) } }
            }.groupedPageSurface()
                .safeAreaInset(edge: .top) {
                    SearchField(title: "搜索聊天图片", text: $library.search, identifier: "im.avatar.resources.search")
                }
                .navigationTitle("聊天图片").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .task(id: library.query) { await library.observe() }
        .task(id: selection) {
            guard let key = selection else { return }
            do {
                let value = try await library.avatarSelection(for: key)
                try Task.checkCancellation()
                choose(value); dismiss()
            } catch is CancellationError { }
            catch { feedback = ResourceFailure.message(error); selection = nil }
        }
    }
}
