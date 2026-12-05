import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit
import AVKit
import UniformTypeIdentifiers

struct ConversationTimelineActivityRow: View {
    let activity: ConversationTimelineItem.Activity

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 24)
            .accessibilityLabel("系统提示")
            .accessibilityValue(text)
            .accessibilityIdentifier("im.timeline.activity.\(activity.id)")
    }

    private var text: String {
        switch activity.kind {
        case .directMessageRestricted:
            "当前无法向此会话发送消息"
        case .systemAccountReadOnly:
            "此系统账号仅用于发送通知"
        }
    }
}
