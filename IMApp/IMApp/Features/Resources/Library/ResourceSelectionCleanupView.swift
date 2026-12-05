import IMClientKit
import SwiftUI

struct ResourceSelectionCleanupView: View {
    @State private var selectionCleanupPath = NavigationPath()

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var selection: ResourceSelectionStore
    let preview: ResourceSelectionCleanupPlan
    var body: some View {
        NavigationStack(path: $selectionCleanupPath) {
            List {
                Section {
                    ResourceMetadataRow(title: "所选资源", value: preview.resourceCount.formatted())
                    ResourceMetadataRow(title: "预计释放", value: ResourceFormatting.bytes(preview.plan.estimatedBytes))
                    ResourceMetadataRow(title: "可清理本机文件", value: preview.plan.fileIDs.count.formatted())
                    ResourceMetadataRow(title: "未下载资源", value: preview.absentResourceCount.formatted())
                    ResourceMetadataRow(title: "当前不可访问资源", value: preview.unavailableResourceCount.formatted())
                    ResourceMetadataRow(title: "受保护文件", value: preview.plan.skippedCount.formatted())
                }
                Section {
                    Text("仅清理所选资源对应的本机缓存，不删除消息或云端资源。多个来源可能共用同一文件，清理后都可能需要重新下载。使用中、保留本机及待发送原件会跳过；执行前再次核对，最终释放量以实际结果为准。")
                        .foregroundStyle(Color.primary)
                    Button(role: .destructive) { selection.commitCleanup() } label: {
                        if selection.isBusy { ProgressView("正在清理") }
                        else { Text("清理所选缓存") }
                    }.buttonStyle(PrimaryButtonStyle())
                        .disabled(selection.isBusy || preview.plan.fileIDs.isEmpty)
                        .accessibilityIdentifier("im.resources.selection.cleanup.confirm")
                }
            }.id(dynamicTypeSize).groupedPageSurface()
                .navigationTitle("所选缓存清理").navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(Color(uiColor: .systemGroupedBackground), for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbarColorScheme(colorScheme, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成", systemImage: "checkmark") { selection.dismissCleanup() }
                            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44).disabled(selection.isBusy)
                            .accessibilityIdentifier("im.resources.selection.cleanup.done")
                    }
                }
                .interactiveDismissDisabled(selection.isBusy)
        }
    }
}
