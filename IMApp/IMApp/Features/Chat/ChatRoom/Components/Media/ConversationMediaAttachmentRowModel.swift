import Foundation
import IMClientKit
import IMCore
import Observation
import UniformTypeIdentifiers

@MainActor
final class ResourcePresentation: Identifiable {
    enum Purpose: Equatable { case preview, share }
    let id = UUID()
    let purpose: Purpose
    let descriptor: ResourceDescriptor
    let lease: ConversationMediaFileLease
    init(purpose: Purpose, descriptor: ResourceDescriptor, lease: ConversationMediaFileLease) {
        self.purpose = purpose
        self.descriptor = descriptor
        self.lease = lease
    }
}

nonisolated enum ResourceFailure {
    static func deniesAccess(_ error: any Error) -> Bool {
        switch error {
        case ClientMediaTransferError.authorizationDenied, ClientMediaTransferError.mediaRejected,
             ClientResourceDirectoryError.notVisible, ResourceStorageError.closed: true
        default: false
        }
    }

    static func message(_ error: any Error) -> String {
        switch error {
        case ResourceAutomaticDownloadError.policyRestricted: "此文件不符合自动下载设置，可调整设置或主动下载。"
        case ResourceDownloadControlError.paused: "下载已暂停，请稍后重试。"
        case ResourceTransferManagementError.actionUnavailable: "任务状态已变化，当前无法执行此操作。"
        case ResourceStorageError.expiredCleanupPlan: "清理预览已过期，请重新预览。"
        case ResourceStorageError.capacityExceeded: "资源任务繁忙或空间不足，请稍后重试。"
        case ResourceStorageError.integrityMismatch, ClientMediaTransferError.checksumMismatch,
             ClientMediaTransferError.byteCountMismatch: "文件校验失败，请重新下载。"
        case ClientMediaTransferError.networkFailure, is URLError: "网络连接中断，联网后可以重试。"
        case ClientMediaTransferError.targetExpired: "下载地址已过期，请重试以刷新授权。"
        case ClientMediaTransferError.authorizationUnavailable: "需要联网验证访问权限。"
        case ClientMediaTransferError.mediaRejected: "此附件未通过检查，无法打开。"
        case ResourceStorageError.fileInUse: "文件正在使用，关闭查看器后重试。"
        case ClientMediaTransferError.serverStatus(429), ClientMediaTransferError.serverStatus(503):
            "服务器繁忙，请在传输任务中查看重试时间。"
        case ClientResourceDirectoryError.notVisible, ResourceStorageError.unavailable,
             ResourceStorageError.closed, ClientMediaTransferError.authorizationDenied,
             MediaFileAccessError.unavailable: "资源当前不可访问，请联网后重试。"
        default: "暂时无法完成，请稍后重试。"
        }
    }
}

/// Owns the file-preview lease and QuickLook item for one chat media row.
/// The View only requests a preview and presents `preview`.
@MainActor
@Observable
final class ConversationMediaAttachmentRowModel {
    private(set) var preview: ResourcePresentation?
    private(set) var fileActionFailure: String?

    /// Returns `true` when the file is no longer available to this account.
    func openFilePreview(
        downloaded: DownloadedConversationMedia,
        presentation: MediaPresentation,
        descriptor: ResourceDescriptor
    ) async -> Bool {
        fileActionFailure = nil
        do {
            let original = try await downloaded.borrowFile()
            let lease: ConversationMediaFileLease
            do {
                if let ext = UTType(mimeType: presentation.contentType)?.preferredFilenameExtension {
                    lease = try await original.forPresentation(fileExtension: ext.lowercased())
                    await original.release()
                } else {
                    lease = original
                }
            } catch {
                await original.release()
                throw error
            }
            guard !Task.isCancelled else {
                await lease.release()
                return false
            }
            await dismissPreview()
            preview = .init(purpose: .preview, descriptor: descriptor, lease: lease)
            return false
        } catch is CancellationError {
            return false
        } catch MediaFileAccessError.unavailable {
            return true
        } catch {
            fileActionFailure = ResourceFailure.message(error)
            return false
        }
    }

    func dismissPreview() async {
        let released = preview
        preview = nil
        if let lease = released?.lease { await lease.release() }
    }
}
