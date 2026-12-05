import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit
import AVKit
import UniformTypeIdentifiers

struct CopyAttachmentsSheet: View {
    @State private var copyAttachmentsPath = NavigationPath()

    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    @Environment(\.dismiss) private var dismiss
    @State private var profilePageID = UUID()
    @State private var selectedTarget: String?
    @State private var feedback: String?

    var body: some View {
        NavigationStack(path: $copyAttachmentsPath) {
            List {
                if store.forwardTargets.isEmpty {
                    ContentUnavailableView("没有可用的目标会话", systemImage: "bubble.left.and.bubble.right")
                }
                ForEach(store.forwardTargets) { target in
                    Button { selectedTarget = target.roomID } label: {
                        HStack {
                            ConversationLabelView(label: target.label)
                            Spacer()
                            if selectedTarget == target.roomID { ProgressView().accessibilityLabel("正在保存复制操作") }
                        }
                    }
                    .disabled(selectedTarget != nil)
                    .accessibilityHint("复制附件到此会话")
                    .accessibilityIdentifier("im.message.copy.target.\(target.roomID)")
                }
                if let feedback { Text(feedback).foregroundStyle(.secondary) }
            }
            .navigationTitle("复制附件到")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("返回") { dismiss() } } }
            .task(id: selectedTarget) {
                guard let target = selectedTarget else { return }
                let saved = await store.copyAttachments(message, to: target)
                guard !Task.isCancelled else { return }
                if saved { dismiss() }
                else { feedback = store.messageActionFeedback; selectedTarget = nil }
            }
        }
        .authorPresentationPage(context: .list(profilePageID))
    }
}
