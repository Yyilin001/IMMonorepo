import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

struct ResourceCenterView: View {
    @State private var storage: ResourceStorageStore
    init(service: ResourceManagementService) { _storage = State(initialValue: .init(service: service)) }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("本机资源文件").foregroundStyle(Color.primary)
                    if let snapshot = storage.content.snapshot {
                        Text(ResourceFormatting.bytes(snapshot.totalBytes)).font(.largeTitle.bold())
                    } else { ProgressView().accessibilityLabel("正在读取资源占用") }
                    Text("集中查看聊天附件，管理下载与本机空间。")
                        .font(.subheadline).foregroundStyle(Color.primary)
                }.padding(.vertical, 10)
            }
            Section {
                NavigationLink(value: ResourceRoute.library(nil)) {
                    ResourceNavigationLabel(title: "浏览资源", symbol: "folder")
                }.accessibilityIdentifier("im.resources.library.open")
                NavigationLink(value: ResourceRoute.transfers) {
                    ResourceNavigationLabel(title: "传输任务", symbol: "arrow.up.arrow.down")
                }.accessibilityIdentifier("im.resources.transfers.open")
            } header: { Text("资源").foregroundStyle(Color.primary) }
            Section {
                NavigationLink(value: ResourceRoute.storage) {
                    ResourceNavigationLabel(title: "存储管理", symbol: "internaldrive")
                }.accessibilityIdentifier("im.resources.storage.open")
            } header: { Text("本机存储").foregroundStyle(Color.primary) }
            Section {
                Text("资源目录覆盖本机已索引的内容。会话中的“聊天文件”可联网补齐该会话的可见历史。")
                    .font(.footnote).foregroundStyle(Color.primary)
            }
        }
        .groupedPageSurface().listRowSpacing(0)
        .navigationTitle("文件与存储").navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .accessibilityIdentifier("im.resources.home")
        .task { await storage.observe() }
    }
}

struct ResourceNavigationLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).frame(width: 28).accessibilityHidden(true)
            Text(title).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 4)
    }
}
