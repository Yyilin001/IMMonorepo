import SwiftUI
import IMClientKit

/// Account-level connection status. The view receives a presentation snapshot and
/// a resume command; it does not read or mutate the app store directly.
struct ConnectionStatusButton: View {
    @State private var connectionStatusPath = NavigationPath()

    struct Presentation {
        let title: String
        let symbol: String
        let statusColor: Color
        let notificationTitle: String
        let syncTitle: String
        let accountWorkPaused: Bool
        let isResumingAccountWork: Bool
    }

    let presentation: Presentation
    var navigationTitle: String? = nil
    let onResume: () -> Void
    @State private var showsDetails = false
    @State private var isHovering = false

    var body: some View {
        Button { showsDetails = true } label: {
            HStack(spacing: 6) {
                Image(systemName: presentation.symbol)
                    .font(.subheadline)
                    .foregroundStyle(presentation.statusColor)
                if let navigationTitle {
                    Text(navigationTitle).font(.headline).foregroundStyle(.primary)
                }
            }
            #if os(macOS)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(isHovering ? Color.primary.opacity(0.07) : Color.clear)
            )
            .contentShape(Capsule())
            #else
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            #endif
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("连接与同步状态")
        .accessibilityValue(presentation.title)
        .accessibilityHint("查看当前状态和详细说明")
        .accessibilityIdentifier("im.connection-status")
        .sheet(isPresented: $showsDetails) {
            NavigationStack(path: $connectionStatusPath) {
                Form {
                    Section {
                        Label {
                            Text(presentation.title)
                        } icon: {
                            Image(systemName: presentation.symbol).foregroundStyle(presentation.statusColor)
                        }
                        .font(.headline)
                    }
                    Section("实时订阅") {
                        Text(presentation.notificationTitle)
                        Text("实时订阅就绪后才能及时接收新消息和状态变化。网络已连接不代表订阅或历史消息同步已经完成。")
                            .foregroundStyle(.secondary)
                    }
                    Section("数据同步") {
                        Text(presentation.syncTitle)
                        if presentation.accountWorkPaused {
                            Text("账户后台同步已暂停，已保存的操作会保留。你可以尝试重新连接。")
                                .foregroundStyle(.secondary)
                            Button(presentation.isResumingAccountWork ? "正在重新连接…" : "重新连接", action: onResume)
                                .disabled(presentation.isResumingAccountWork)
                                .accessibilityIdentifier("im.account-work.resume")
                        } else {
                            Text("此状态表示当前消息同步进度。每条消息是否发送成功，请以聊天中的发送状态为准。")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .groupedPageSurface()
                .navigationTitle("连接与同步")
                .platformInlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showsDetails = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .platformSheetFrame(minWidth: 400, idealWidth: 440, minHeight: 340, idealHeight: 400)
        }
    }
}

extension ConnectionStatusButton.Presentation {
    @MainActor
    init(coverage: AppRealtimeCoverage?, accountWorkPaused: Bool, isResumingAccountWork: Bool) {
        self.accountWorkPaused = accountWorkPaused
        self.isResumingAccountWork = isResumingAccountWork
        switch coverage?.connectionState {
        case .connected:
            title = "已连接"
            symbol = "checkmark.icloud"
            statusColor = .green
        case .disconnected:
            title = "连接已断开"
            symbol = "icloud.slash"
            statusColor = .red
        case .connecting, nil:
            title = "正在连接"
            symbol = "arrow.triangle.2.circlepath"
            statusColor = .blue
        }
        if coverage?.connectionState == .connected {
            switch coverage?.state {
            case .ready:
                notificationTitle = "实时接收正常"
            case .recovering where coverage?.reason != .installing:
                notificationTitle = "正在恢复实时接收"
            default:
                notificationTitle = "正在准备实时接收"
            }
        } else {
            notificationTitle = "实时接收未就绪"
        }
        if accountWorkPaused {
            syncTitle = "同步已暂停"
        } else if coverage?.connectionState != .connected {
            syncTitle = "等待连接后继续同步"
        } else {
            switch coverage?.syncPhase {
            case .live:
                syncTitle = "已同步"
            case .retryWaiting:
                syncTitle = "等待重试同步"
            case .reconciling, .catchingUp:
                syncTitle = "正在同步"
            case .idle, .establishingCoverage, nil:
                syncTitle = "正在准备同步"
            }
        }
    }
}
