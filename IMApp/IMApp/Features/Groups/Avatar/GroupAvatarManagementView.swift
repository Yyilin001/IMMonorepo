import Foundation
import IMClientKit
import IMCore
import SwiftUI
import UIKit

struct GroupAvatarManagementView: View {
    @State private var cropPath = NavigationPath()

    @State private var groupAvatarPath = NavigationPath()

    private let store: GroupAvatarManagementStore
    @State private var isChoosingPhoto = false
    @State private var isReadingPhoto = false
    @State private var selectedPhoto: NormalizedPhoto?
    @State private var processor = ProfileAvatarImageProcessor()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.avatarPipeline) private var pipeline
    @Environment(\.avatarImageStore) private var avatarImageStore
    @State private var groupAvatarImage: SendableImage?

    init(store: GroupAvatarManagementStore) { self.store = store }

    private var groupAvatarResource: ResourceKey? {
        guard let mediaID = store.authority?.state.mediaID else { return nil }
        return .init(home: .room(store.roomID), mediaID: mediaID)
    }

    var body: some View {
        NavigationStack(path: $groupAvatarPath) {
            Form {
                Section {
                    Group {
                        if let groupAvatarImage {
                            Image(uiImage: groupAvatarImage.image).resizable().scaledToFill()
                                .frame(width: 144, height: 144)
                                .clipShape(RoundedRectangle(cornerRadius: 46.08))
                        } else {
                            AuthorizedGroupAvatarView(roomID: store.roomID, size: 144)
                        }
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
                }.listRowBackground(Color.clear).listRowSeparator(.hidden)
                Section {
                    Button("从相册选择", systemImage: "photo.on.rectangle") { isChoosingPhoto = true }
                        .disabled(!store.canUpload || isReadingPhoto)
                        .accessibilityIdentifier("im.group.avatar.library")
                } footer: { accessDescription }
                if isReadingPhoto { Section { ProgressView("正在读取照片…") } }
                if !store.drafts.isEmpty {
                    Section("本机头像草稿") {
                        ForEach(store.drafts) { image in
                            GroupAvatarDraftRow(store: store, image: image)
                        }
                    }
                }
                if !store.pending.isEmpty {
                    Section("头像更新") {
                        ForEach(store.pending) { intent in pendingRow(intent) }
                    }
                }
                if let focus = store.focusedOperationID, store.didReadPending, !store.pending.contains(where: { $0.id == focus }) {
                    Section { Text("选中的更改已处理完成。").accessibilityIdentifier("im.group.avatar.focus-completed") }
                }
                if store.isPerformingAction { Section { ProgressView("正在处理…") } }
                if let feedback = store.feedback {
                    Section { Text(feedback).foregroundStyle(.secondary).accessibilityIdentifier("im.group.avatar.feedback") }
                }
            }
            .groupedPageSurface()
            .refreshable { store.refresh() }
            .navigationTitle("群头像")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("im.group.avatar.done")
                }
            }
        }
        .photoLibraryPicker(isPresented: $isChoosingPhoto, isImporting: $isReadingPhoto, maximumSelectionCount: 1) { selectedPhoto = $0 }
        .sheet(isPresented: Binding(get: { selectedPhoto != nil }, set: { if !$0 { selectedPhoto = nil } })) {
            if let selectedPhoto {
                NavigationStack(path: $cropPath) {
                    ProfileAvatarCropView(photo: selectedPhoto, processor: processor) { photo in
                        guard store.canUpload else { return "当前无法更改群头像，请关闭后刷新重试。" }
                        store.importPhoto(photo)
                        return nil
                    }
                }
            }
        }
        .task(id: groupAvatarResource) {
            guard let groupAvatarResource, let avatarImageStore else { groupAvatarImage = nil; return }
            let request = AvatarResourceRequest(key: groupAvatarResource, roomID: store.roomID, audience: .room(store.roomID))
            guard let image = await avatarImageStore.image(for: request, pixels: 432) else { return }
            guard !Task.isCancelled else { return }
            groupAvatarImage = image
        }
        .task(id: phase) {
            if phase == .active { await store.observe() }
            else { store.suspend() }
        }
        .task(id: store.deadline) {
            guard let deadline = store.deadline else { return }
            do { try await ContinuousClock().sleep(until: deadline); try Task.checkCancellation(); store.expirePermission(deadline) }
            catch { }
        }
        .task(id: store.presentationInvalidationGeneration) {
            guard store.presentationInvalidationGeneration > 0 else { return }
            await pipeline?.groups.invalidate(roomID: store.roomID)
        }
        .onDisappear { isChoosingPhoto = false; store.suspend() }
    }

    @ViewBuilder private var accessDescription: some View {
        if let authority = store.displayAuthority {
            if store.isStale { Text("显示上次读取的状态，请刷新后再管理群头像。") }
            else if !authority.canManage { Text("只有群主可以更改群头像。") }
            else if let maximum = authority.maximumUploadBytes {
                Text("JPEG 或 PNG，最大 \(ByteCountFormatter.string(fromByteCount: maximum, countStyle: .file))。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else { Text("暂时无法上传新头像，请稍后刷新。") }
        } else if case .forbidden = store.snapshot?.access {
            Text("当前无法访问群头像。")
        } else { Text("请刷新以获取当前头像和管理权限。") }
    }

    @ViewBuilder private func pendingRow(_ intent: GroupAvatarIntent) -> some View {
        HStack(spacing: 12) {
            if intent.stage == .closed || intent.stage == .needsAttention {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text("头像未更新，原头像仍保留")
            } else {
                ProgressView()
                Text("正在更新头像…")
            }
        }.accessibilityIdentifier("im.group.avatar.updating")
        if intent.stage == .closed {
            Button("重新尝试", systemImage: "arrow.clockwise") { store.replace(intent) }
                .disabled(!store.canReplace(intent)).accessibilityIdentifier("im.group.avatar.retry-closed")
            Button("取消这次更改", role: .destructive) { store.act(intent, action: .abandon) }
                .disabled(store.isPerformingAction).accessibilityIdentifier("im.group.avatar.abandon")
        } else if !intent.submissionStarted {
            if intent.stage == .needsAttention {
                Button("重新尝试", systemImage: "arrow.clockwise") { store.act(intent, action: .retry) }
                    .disabled(!store.canRetryPreparation(intent)).accessibilityIdentifier("im.group.avatar.retry")
            }
            Button("取消这次更改", role: .destructive) { store.act(intent, action: .cancel) }
                .disabled(store.isPerformingAction).accessibilityIdentifier("im.group.avatar.cancel-preparation")
        } else {
            Text("可以离开此页面，恢复连接后会继续更新。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

}

private struct GroupAvatarDraftRow: View {
    let store: GroupAvatarManagementStore
    let image: StagedConversationAttachment
    @Environment(\.mediaThumbnailCache) private var cache
    @State private var model = GroupAvatarDraftPreviewModel()

    private var groupAvatarResource: ResourceKey? {
        guard let mediaID = store.authority?.state.mediaID else { return nil }
        return .init(home: .room(store.roomID), mediaID: mediaID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if let preview = model.preview {
                    Image(uiImage: preview).resizable().scaledToFill()
                        .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("头像草稿预览")
                }
                VStack(alignment: .leading) {
                    Text(image.displayName)
                    Text(image.availability == .local ? "仅存本机，尚未提交" : "原件不可用，请移除后重新选择")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Button("继续提交") { store.submitDraft(image) }
                .disabled(!store.canUpload || image.availability != .local)
                .accessibilityIdentifier("im.group.avatar.draft.submit")
            Button("移除草稿", role: .destructive) { store.discardDraft(image) }
                .disabled(store.isPerformingAction)
                .accessibilityIdentifier("im.group.avatar.draft.discard")
        }
        .buttonStyle(.bordered)
        .task(id: image.localAssetID) {
            guard let cache else { return }
            await model.load(image: image, cache: cache, store: store)
        }
    }
}
