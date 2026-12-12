import Foundation
import IMClientKit
import IMCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import UniformTypeIdentifiers

#if canImport(UIKit)
struct LocalMediaShareSheet: UIViewControllerRepresentable {
    let lease: ConversationMediaFileLease
    func makeCoordinator() -> Coordinator { Coordinator(lease: lease) }
    func makeUIViewController(context: Context) -> UIActivityViewController {
        // UIKit vends its native URL representation and sandbox extension.
        // This is a named FileStore export lease, never a provider/signed URL
        // or the canonical cache path. The coordinator survives nested export.
        let controller = UIActivityViewController(activityItems: [lease.fileURL], applicationActivities: nil)
        let coordinator = context.coordinator
        controller.completionWithItemsHandler = { _, _, _, _ in coordinator.finish() }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) { }
    static func prepareLease(_ original: ConversationMediaFileLease, kind: MediaPresentation.Kind,
                             contentType: String, displayName: ResourceDisplayName?) async throws -> ConversationMediaFileLease {
        do {
            let ext = (UTType(mimeType: contentType) ?? .data).preferredFilenameExtension ?? "dat"
            let name = try ResourceExportFileName(displayName?.value ?? (title(for: kind) + "." + ext))
            let exported = try await original.forExport(fileName: name)
            await original.release()
            return exported
        } catch { await original.release(); throw error }
    }
    private static func title(for kind: MediaPresentation.Kind) -> String {
        switch kind { case .image: "图片"; case .animatedImage: "动图"; case .video: "视频"; case .audio: "音频"; case .file: "文件" }
    }
    static func dismantleUIViewController(_ controller: UIActivityViewController, coordinator: Coordinator) {
        // An account/page removal also terminates the presented controller.
        // Do not release merely because the source row has disappeared.
        if controller.presentingViewController != nil {
            controller.dismiss(animated: false) { coordinator.finish() }
        } else { coordinator.finish() }
    }
    @MainActor final class Coordinator {
        private var lease: ConversationMediaFileLease?
        init(lease: ConversationMediaFileLease) { self.lease = lease }
        func finish() {
            let retained = lease; lease = nil
            Task { await retained?.release() }
        }
    }
}
#elseif canImport(AppKit)
struct LocalMediaShareSheet: View {
    let lease: ConversationMediaFileLease
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("分享或导出文件").font(.headline)
            Text(lease.fileURL.lastPathComponent).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                ShareLink(item: lease.fileURL) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([lease.fileURL])
                }
                Button("完成") { dismiss() }
            }
        }
        .padding(24)
        .frame(minWidth: 320)
        .onDisappear {
            let released = lease
            Task { await released.release() }
        }
    }

    static func prepareLease(_ original: ConversationMediaFileLease, kind: MediaPresentation.Kind,
                             contentType: String, displayName: ResourceDisplayName?) async throws -> ConversationMediaFileLease {
        do {
            let ext = (UTType(mimeType: contentType) ?? .data).preferredFilenameExtension ?? "dat"
            let name = try ResourceExportFileName(displayName?.value ?? (title(for: kind) + "." + ext))
            let exported = try await original.forExport(fileName: name)
            await original.release()
            return exported
        } catch { await original.release(); throw error }
    }

    private static func title(for kind: MediaPresentation.Kind) -> String {
        switch kind { case .image: "图片"; case .animatedImage: "动图"; case .video: "视频"; case .audio: "音频"; case .file: "文件" }
    }
}
#endif

/// Share only a named export lease. UIKit or AppKit owns it through the end
/// of the activity, including a system picker presented above the first sheet.
struct ResourceOriginalShareButton: View {
    let downloaded: DownloadedConversationMedia
    let presentation: MediaPresentation
    let onFailure: @MainActor () -> Void
    @Environment(ConversationDetailStore.self) private var conversation: ConversationDetailStore?
    @State private var preparing = false
    @State private var lease: ConversationMediaFileLease?
    @State private var failure: String?

    var body: some View {
        Button("分享原件", systemImage: "square.and.arrow.up") { preparing = true }
            .font(.caption)
            .frame(minHeight: 44)
            .disabled(preparing)
            .task(id: preparing) {
                guard preparing else { return }
                defer { preparing = false }
                do {
                    let original = try await downloaded.borrowFile()
                    let value = try await LocalMediaShareSheet.prepareLease(original, kind: presentation.kind,
                        contentType: presentation.contentType, displayName: presentation.resourceDescriptor?.displayName)
                    guard !Task.isCancelled else { await value.release(); return }
                    failure = nil
                    lease = value
                } catch is CancellationError {} catch MediaFileAccessError.unavailable { onFailure() }
                catch { failure = ResourceFailure.message(error) }
            }
            .sheet(item: $lease) { value in
                LocalMediaShareSheet(lease: value)
                    .onAppear { conversation?.setMediaPresented(true, id: value.id) }
                    .onDisappear { conversation?.setMediaPresented(false, id: value.id) }
            }
        if let failure { Text(failure).font(.caption) }
    }
}
