//
//  IMAppApp.swift
//  IMApp
//
//  Created by yy on 2026/3/25.
//

import SwiftUI

/// 应用入口。
///
/// 它把推送代理接入 SwiftUI 生命周期，并把根视图的创建交给 `RootView`。
@main
struct IMAppApp: App {
    #if canImport(UIKit)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #elseif canImport(AppKit)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    var body: some Scene {
        WindowGroup {
            RootView(configuration: appDelegate.launchConfiguration, store: appDelegate.store)
                .tint(VisualStyle.accent)
                .background(KeyboardDismissal())
                #if os(macOS)
                .formStyle(.grouped)
                .frame(minWidth: 920, minHeight: 620)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1120, height: 740)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .textEditing) {
                Button("搜索会话或联系人") {
                    NotificationCenter.default.post(name: .imFocusInlineSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
            }
        }
        #endif
    }
}

extension Notification.Name {
    static let imFocusInlineSearch = Notification.Name("com.stskcxfz.imapp.focusInlineSearch")
}
