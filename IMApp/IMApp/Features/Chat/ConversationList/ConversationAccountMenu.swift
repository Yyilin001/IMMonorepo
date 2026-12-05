import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit

struct ConversationAccountMenu: View {
    let canOpenPublicIdentity: Bool
    let canOpenDeviceSessions: Bool
    let openPublicIdentity: @MainActor () -> Void
    let openDeviceSessions: @MainActor () -> Void
    let openPrivacySettings: @MainActor () -> Void
    let openAccountSecurity: @MainActor () -> Void
    let signOut: @MainActor () -> Void

    var body: some View {
        Menu {
            if canOpenPublicIdentity {
                Button("我的资料", action: openPublicIdentity)
                    .accessibilityIdentifier("im.identity.open")
            }
            if canOpenDeviceSessions {
                Button("登录设备", action: openDeviceSessions)
                    .accessibilityIdentifier("im.device-sessions.open")
            }
            Button("消息接收设置", action: openPrivacySettings)
                .accessibilityIdentifier("im.privacy.open")
            Button("账号安全", action: openAccountSecurity)
                .accessibilityIdentifier("im.security.open")
            Button("退出登录", role: .destructive, action: signOut)
                .accessibilityIdentifier("im.sign-out")
        } label: {
            Image(systemName: "person.crop.circle")
                .font(.title2)
        }
        .accessibilityLabel("账户和设置")
        .accessibilityHint("打开资料、消息接收设置和退出登录菜单")
        .accessibilityIdentifier("im.account-menu")
    }
}
