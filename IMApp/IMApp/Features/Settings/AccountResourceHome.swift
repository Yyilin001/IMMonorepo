import Foundation
import IMClientKit
import IMCore
import SwiftUI

/// All file views use the same authenticated account services as the chat.
struct AccountResourceLibrary: Sendable {
    let center: ResourceCenter
    let downloader: any ConversationMediaDownloading
    let reader: any RoomResourceDirectoryReading
    let changes: ProjectionChangeNotifier
}

private enum AccountResourceLibraryKey: EnvironmentKey {
    static let defaultValue: AccountResourceLibrary? = nil
}

extension EnvironmentValues {
    var accountResourceLibrary: AccountResourceLibrary? {
        get { self[AccountResourceLibraryKey.self] }
        set { self[AccountResourceLibraryKey.self] = newValue }
    }
}

extension ResourceCategory {
    var displayTitle: String {
        switch self {
        case .all: "全部"
        case .image: "图片"
        case .video: "视频"
        case .audio: "音频"
        case .file: "文件"
        }
    }
}

enum ResourceDisplay {
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
    static func symbol(_ kind: MediaPresentation.Kind) -> String {
        switch kind {
        case .image, .animatedImage: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .file: "doc"
        }
    }
}

struct AccountResourceHome: View {
    let library: AccountResourceLibrary

    var body: some View {
        PlatformGroupedList {
            Section {
                NavigationLink { AccountResourceDirectory(library: library) } label: {
                    Label("浏览文件", systemImage: "folder")
                }.accessibilityIdentifier("im.resources.directory")
                NavigationLink { AccountResourceTransfers(center: library.center) } label: {
                    Label("传输任务", systemImage: "arrow.up.arrow.down.circle")
                }.accessibilityIdentifier("im.resources.transfers")
            }
            Section {
                NavigationLink { ResourceStorageSettings(center: library.center) } label: {
                    Label("管理存储空间", systemImage: "internaldrive")
                }.accessibilityIdentifier("im.resources.storage")
                NavigationLink { ResourceNetworkSettings(center: library.center) } label: {
                    Label("下载与网络", systemImage: "network")
                }.accessibilityIdentifier("im.resources.network")
            }
        }
        .groupedPageSurface()
        .navigationTitle("文件与存储")
        .platformInlineNavigationTitle()
    }
}

private struct ResourceNetworkSettings: View {
    let center: ResourceCenter
    @State private var preferences = ResourceDownloadNetworkPreferences()
    @State private var enabled: Set<ResourceCategory> = []
    @State private var limit: Int64 = 10
    @State private var saved: ResourceDownloadNetworkPreferences?
    @State private var failure: String?
    @State private var saving = false

    var body: some View {
        Form {
            if saved != nil {
                Section {
                    Toggle("允许蜂窝网络下载", isOn: $preferences.allowsCellular)
                    Toggle("允许低数据模式下载", isOn: $preferences.allowsConstrained)
                } header: { Text("手动下载") } footer: {
                    Text("设置对新请求和重试生效，已经开始的系统任务会继续。")
                }
                Section {
                    ForEach(ResourceCategory.allCases.filter { $0 != .all }, id: \.self) { category in
                        Toggle(category.displayTitle, isOn: selection(category))
                    }
                    Picker("单个原件上限", selection: $limit) {
                        ForEach(Array(Set([1, 5, 10, 20, 50, limit])).sorted(), id: \.self) { value in
                            Text("\(value) MiB").tag(value)
                        }
                    }.disabled(enabled.isEmpty)
                } header: { Text("自动下载原件") } footer: {
                    Text("仅在非蜂窝且不受限的网络上自动下载。全部关闭时，仍可查看预览并手动下载。")
                }
            }
            if let failure {
                Section {
                    Text(failure).foregroundStyle(.secondary)
                    if saved == nil { Button("重新读取") { Task { await load() } } }
                }
            } else if saved == nil { ProgressView("正在读取网络设置") }
        }
        .formStyle(.grouped)
        .disabled(saving)
        .navigationTitle("下载与网络")
        .platformInlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { Task { await save() } }
                    .disabled(saved == nil || saving || edited == saved)
                    .accessibilityIdentifier("im.resources.network.save")
            }
        }
        .task { if saved == nil { await load() } }
    }

    private func selection(_ category: ResourceCategory) -> Binding<Bool> {
        .init(get: { enabled.contains(category) }, set: { value in
            if value { enabled.insert(category) } else { enabled.remove(category) }
        })
    }

    private var edited: ResourceDownloadNetworkPreferences? {
        guard let policy = try? ResourceAutomaticDownloadPolicy(categories: enabled, maximumByteCount: limit * 1_024 * 1_024) else { return nil }
        return .init(allowsCellular: preferences.allowsCellular, allowsConstrained: preferences.allowsConstrained, automaticDownloads: policy)
    }

    private func load() async {
        do {
            let value = try await center.downloadNetworkPreferences()
            try Task.checkCancellation()
            preferences = value
            enabled = value.automaticDownloads.categories
            limit = max(1, value.automaticDownloads.maximumByteCount / 1_024 / 1_024)
            saved = value
            failure = nil
        } catch is CancellationError {} catch { failure = ResourceFailure.message(error) }
    }

    private func save() async {
        guard let value = edited, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try await center.setDownloadNetworkPreferences(value)
            failure = nil
            saved = value
        } catch is CancellationError {} catch { failure = ResourceFailure.message(error) }
    }
}

struct ResourceStorageSettings: View {
    let center: ResourceCenter
    @State private var snapshot: ResourceStorageSnapshot?
    @State private var report: String?
    @State private var failure: String?
    @State private var plan: ResourceCleanupPlan?
    @State private var busy = false

    var body: some View {
        PlatformGroupedList {
            if let snapshot {
                Section {
                    if let total = snapshot.totalIncludingIndexBytes {
                        usage("共计", total)
                    } else {
                        usage("文件小计", snapshot.totalBytes)
                    }
                    usage("普通缓存", snapshot.otherCacheBytes)
                    usage("头像缓存", snapshot.avatarCacheBytes)
                    usage("本机保留", snapshot.bytes(for: .retained))
                    usage("草稿与待发送原件", snapshot.bytes(for: .original))
                    usage("临时传输", snapshot.transferAllocatedBytes + snapshot.backgroundAllocatedBytes)
                    LabeledContent("资源索引", value: snapshot.indexBytes.map(ResourceDisplay.bytes) ?? "未知")
                        .accessibilityIdentifier("im.resources.storage.index")
                } header: {
                    Text("本机资源占用")
                } footer: {
                    Text(snapshot.indexBytes == nil
                        ? "无法单独统计资源索引，文件小计仅统计本机文件和临时传输。"
                        : "资源索引包含文件目录和传输记录，每 30 秒最多统计一次。清理缓存会保留索引。")
                }
                Section {
                    usage("缓存上限", snapshot.quota.policy.maximumCacheBytes)
                    Button("预览可清理的文件") { Task { await preview() } }
                        .accessibilityIdentifier("im.resources.storage.preview")
                } footer: {
                    Text("仅清理可重新下载的缓存和可回收的临时文件。草稿、待发原件、本机保留和正在使用的文件会跳过。")
                }
            }
            if busy { ProgressView("正在检查文件") }
            if let report { Text(report).font(.footnote) }
            if let failure {
                Text(failure).foregroundStyle(.secondary)
                Button("重新读取") { Task { await reload() } }
            }
        }
        .disabled(busy)
        .groupedPageSurface()
        .navigationTitle("管理存储空间")
        .platformInlineNavigationTitle()
        .task { await reload() }
        .refreshable { await reload() }
        .alert("清理本机缓存？", isPresented: hasPlan, presenting: plan) { value in
            Button("清理", role: .destructive) { Task { await clean(value) } }
            Button("取消", role: .cancel) {}
        } message: { value in
            Text("预计释放 \(ResourceDisplay.bytes(value.estimatedBytes))，将跳过 \(value.skippedCount) 项。清理后再次查看时可能需要下载。")
        }
    }

    private var hasPlan: Binding<Bool> {
        .init(get: { plan != nil }, set: { if !$0 { plan = nil } })
    }

    private func usage(_ label: String, _ bytes: Int64) -> some View {
        LabeledContent(label, value: ResourceDisplay.bytes(bytes))
    }

    private func reload() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let value = try await center.storageSnapshot(reconcile: true)
            try Task.checkCancellation()
            snapshot = value
            failure = nil
        } catch is CancellationError {} catch { failure = ResourceFailure.message(error) }
    }

    private func preview() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let value = try await center.planCleanup()
            try Task.checkCancellation()
            failure = nil
            if value.fileIDs.isEmpty && value.transferStagingIDs.isEmpty {
                report = "目前没有可清理的文件。"
            } else {
                plan = value
            }
        } catch is CancellationError {} catch { failure = ResourceFailure.message(error) }
    }

    private func clean(_ value: ResourceCleanupPlan) async {
        guard !busy else { return }
        busy = true
        do {
            let result = try await center.commitCleanup(value)
            try Task.checkCancellation()
            report = "已释放 \(ResourceDisplay.bytes(result.releasedBytes))，跳过 \(result.skippedCount) 项，失败 \(result.failedCount) 项。"
            busy = false
            await reload()
        } catch is CancellationError { busy = false }
        catch { busy = false; failure = ResourceFailure.message(error) }
    }
}
