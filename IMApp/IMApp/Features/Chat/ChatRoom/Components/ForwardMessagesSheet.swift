import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit
import AVKit
import UniformTypeIdentifiers

struct ForwardMessagesSheet: View {
    @State private var forwardPath = NavigationPath()

    @Bindable var store: ConversationDetailStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTargetRoomIDs: Set<String> = []
    @State private var selectionFeedback: String?
    @State private var profilePageID = UUID()

    var body: some View {
        NavigationStack(path: $forwardPath) {
            List {
                Section("已选消息") {
                    Text("\(store.selectedForwardMessageIDs.count) 条消息")
                        .accessibilityIdentifier("im.message.forward.source-count")
                }
                Section("目标会话") {
                    if store.forwardTargets.isEmpty {
                        ContentUnavailableView("没有可用的目标会话", systemImage: "bubble.left.and.bubble.right")
                    } else {
                        ForEach(store.forwardTargets) { target in
                            Button {
                                toggle(target)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: selectedTargetRoomIDs.contains(target.roomID) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selectedTargetRoomIDs.contains(target.roomID) ? Color.accentColor : Color.secondary)
                                    ConversationLabelView(label: target.label)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityValue(selectedTargetRoomIDs.contains(target.roomID) ? "已选择" : "未选择")
                            .accessibilityHint("选择为转发目标")
                            .accessibilityIdentifier("im.message.forward.target.\(target.roomID)")
                        }
                    }
                }
                if let selectionFeedback {
                    Section {
                        Text(selectionFeedback)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("im.message.forward.feedback")
                    }
                }
            }
            .navigationTitle("转发到")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回") { dismiss() }
                        .accessibilityIdentifier("im.message.forward.back")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") {
                        let targets = Array(selectedTargetRoomIDs)
                        Task {
                            if await store.forwardSelectedMessages(to: targets) { dismiss() }
                        }
                    }
                    .disabled(selectedTargetRoomIDs.isEmpty || store.isForwardingMessages)
                    .accessibilityValue(store.isForwardingMessages ? "正在保存转发操作" : "")
                    .accessibilityIdentifier("im.message.forward.send")
                }
            }
        }
        .authorPresentationPage(context: .list(profilePageID))
    }

    private func toggle(_ target: ConversationForwardTarget) {
        if selectedTargetRoomIDs.contains(target.roomID) {
            selectedTargetRoomIDs.remove(target.roomID)
            selectionFeedback = nil
        } else if selectedTargetRoomIDs.count < ForwardMessagesCommand.maximumTargetRooms {
            selectedTargetRoomIDs.insert(target.roomID)
            selectionFeedback = nil
        } else {
            selectionFeedback = "一次最多转发到 \(ForwardMessagesCommand.maximumTargetRooms) 个会话。"
        }
    }
}
