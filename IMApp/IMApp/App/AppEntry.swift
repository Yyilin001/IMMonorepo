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
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            RootView(configuration: appDelegate.launchConfiguration, store: appDelegate.store)
                .tint(VisualStyle.accent)
                .background(KeyboardDismissal())
        }
    }
}
