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

/// 菜单在选择后立即消失，导出任务和系统分享面板由消息气泡持有。
struct MessageOriginalSharePresenter: ViewModifier {
    let store: ConversationDetailStore
    let message: ConversationMessageItem
    @Binding var selection: MediaReference?
    @State private var lease: ConversationMediaFileLease?
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .task(id: selection) {
                guard let media = selection else { return }
                defer { if selection == media { selection = nil } }
                guard !message.isWithdrawn, message.media.contains(media),
                      case .downloaded(let downloaded) = store.mediaDownloadState(for: media) else { return }
                let presentation = message.presentation(for: media)
                do {
                    let original = try await downloaded.borrowFile()
                    let value = try await LocalMediaShareSheet.prepareLease(original, kind: presentation.kind,
                        contentType: presentation.contentType, displayName: presentation.resourceDescriptor?.displayName)
                    guard !Task.isCancelled, selection == media else { await value.release(); return }
                    lease = value
                } catch is CancellationError {} catch MediaFileAccessError.unavailable { store.mediaFileUnavailable(downloaded) }
                catch { failure = ResourceFailure.message(error) }
            }
            .sheet(item: $lease) { value in
                LocalMediaShareSheet(lease: value)
                    .onAppear { store.setMediaPresented(true, id: value.id) }
                    .onDisappear { store.setMediaPresented(false, id: value.id) }
            }
            .onChange(of: message.isWithdrawn) { _, withdrawn in
                if withdrawn { selection = nil; lease = nil }
            }
            .alert("无法分享原件", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
    }
}
