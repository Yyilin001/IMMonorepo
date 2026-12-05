import Foundation
import IMClientKit
import IMCore
import SwiftUI

enum ResourceRoute: Hashable {
    case home, library(RoomID?), detail(ResourceKey), storage, downloadSettings, transfers, businessOwners(ManagedResourceTransferID)
}
private struct ResourceNavigationKey: EnvironmentKey {
    static let defaultValue: RootNavigationStore? = nil
}
extension EnvironmentValues {
    var resourceNavigation: RootNavigationStore? {
        get { self[ResourceNavigationKey.self] }
        set { self[ResourceNavigationKey.self] = newValue }
    }
}

private struct ResourceDestinations: ViewModifier {
    let service: ResourceManagementService?
    let navigation: RootNavigationStore
    let profile: PublicIdentitySettingsStore?
    let groups: (@MainActor @Sendable (RoomID, GroupAvatarOperationID) -> GroupAvatarManagementStore)?
    @MainActor private var businessManagers: ResourceBusinessManagers {
        ResourceBusinessManagers(profile: profile?.resourceIntentManager, group: groups)
    }
    func body(content: Content) -> some View {
        content.navigationDestination(for: ResourceRoute.self) { route in
            Group {
                if let service {
                    switch route {
                    case .home: ResourceCenterView(service: service)
                    case .library(let room): ResourceLibraryView(room: room, service: service)
                    case .storage: ResourceStorageView(service: service)
                    case .downloadSettings: ResourceDownloadSettingsView(service: service)
                    case .transfers: ResourceTransferView(service: service)
                    case .detail(let key): ResourceDetailView(key: key, service: service)
                    case .businessOwners(let transfer): ResourceBusinessOwnersView(transfer: transfer, service: service, managers: businessManagers)
                    }
                } else { ContentUnavailableView("资源中心不可用", systemImage: "folder", description: Text("请重新打开当前账号。")) }
            }
            .environment(\.resourceNavigation, navigation)
        }
        .environment(\.resourceNavigation, navigation)
    }
}
extension View {
    func resourceDestinations(service: ResourceManagementService?, navigation: RootNavigationStore,
                                profile: PublicIdentitySettingsStore? = nil, groups: (@MainActor @Sendable (RoomID, GroupAvatarOperationID) -> GroupAvatarManagementStore)? = nil) -> some View {
        modifier(ResourceDestinations(service: service, navigation: navigation, profile: profile, groups: groups))
    }
}

enum ResourceFormatting {
    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
    static func duration(_ milliseconds: Int64) -> String {
        // Divide before rounding so even a decoded Int64.max cannot overflow.
        let positive = max(0, milliseconds)
        let seconds = positive / 1000 + (positive % 1000 == 0 ? 0 : 1)
        let hours = seconds / 3600, minutes = seconds % 3600 / 60, remainder = seconds % 60
        var parts: [String] = []
        if hours > 0 { parts.append("\(hours) 小时") }
        if minutes > 0 { parts.append("\(minutes) 分") }
        if remainder > 0 || parts.isEmpty { parts.append("\(remainder) 秒") }
        return parts.joined(separator: " ")
    }
    static func title(_ category: ResourceCategory) -> String {
        switch category { case .all: "全部"; case .image: "图片"; case .video: "视频"; case .audio: "音频"; case .file: "文件" }
    }
    static func symbol(_ kind: MediaPresentation.Kind) -> String {
        switch kind { case .image, .animatedImage: "photo"; case .video: "film"; case .audio: "waveform"; case .file: "doc" }
    }
    static func color(_ kind: MediaPresentation.Kind) -> Color {
        switch kind { case .image, .animatedImage: .blue; case .video: .purple; case .audio: .orange; case .file: .teal }
    }
}
