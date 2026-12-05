import Foundation
import SwiftUI

struct MessageAccessibilityActions: ViewModifier {
    let canEdit: Bool
    let canWithdraw: Bool
    let canUseMessageMenu: Bool
    let reply: () -> Void
    let forward: () -> Void
    let createFavorite: () -> Void
    let edit: () -> Void
    let withdraw: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        Group {
            if canEdit && canWithdraw {
                content
                    .accessibilityAction(named: "编辑消息") { edit() }
                    .accessibilityAction(named: "撤回消息") { withdraw() }
            } else if canEdit {
                content.accessibilityAction(named: "编辑消息") { edit() }
            } else if canWithdraw {
                content.accessibilityAction(named: "撤回消息") { withdraw() }
            } else {
                content
            }
        }
        .modifier(MessageMenuAccessibilityActions(
            isAvailable: canUseMessageMenu,
            reply: reply,
            forward: forward,
            createFavorite: createFavorite
        ))
    }
}

struct MessageMenuAccessibilityActions: ViewModifier {
    let isAvailable: Bool
    let reply: () -> Void
    let forward: () -> Void
    let createFavorite: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isAvailable {
            content
                .accessibilityAction(named: "回复消息") { reply() }
                .accessibilityAction(named: "转发消息") { forward() }
                .accessibilityAction(named: "收藏") { createFavorite() }
        } else {
            content
        }
    }
}

/// 有界的多目标选择器。
///
/// 它刻意只接收会话列表存储提供的紧凑列表快照；
/// 在该页面渲染期间不会去查询或修改房间状态。
