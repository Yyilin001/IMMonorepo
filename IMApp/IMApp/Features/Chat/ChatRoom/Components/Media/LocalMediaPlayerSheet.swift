import AVKit
import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

@MainActor
struct LocalMediaPlayerSheet: View {
    @State private var playerPath = NavigationPath()

    let downloaded: DownloadedConversationMedia?
    let kind: MediaPresentation.Kind
    var contentType: String? = nil
    let accessibilityIdentifier: String
    let onUnavailable: @MainActor () -> Void
    var stream: (@MainActor () async throws -> ResourcePlaybackSession?)? = nil
    var onDownload: (@MainActor () -> Void)? = nil
    @State private var problem: String?
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = LocalMediaPlayerModel()

    var body: some View {
        NavigationStack(path: $playerPath) {
            Group {
                if model.failed || problem != nil {
                    ContentUnavailableView {
                        Label("暂时无法播放", systemImage: "play.slash")
                    } description: {
                        Text(problem ?? "请重试，或下载完整文件后打开。")
                    } actions: {
                        Button("重试") { attempt += 1 }
                        if let onDownload {
                            Button("下载完整文件") { dismiss(); onDownload() }
                        }
                    }
                } else if model.player == nil {
                    ProgressView("正在准备播放")
                } else if kind == .video, let player = model.player {
                    DuoTabletopMediaContainer {
                        VideoPlayer(player: player)
                            .accessibilityLabel("视频播放器")
                    } secondary: {
                        videoTabletopControls
                    }
                } else {
                    VStack(spacing: 20) {
                        Image(systemName: "waveform")
                            .font(.system(size: 44))
                            .accessibilityHidden(true)
                        Button(model.isPlaying ? "暂停音频" : "播放音频", systemImage: model.isPlaying ? "pause.circle.fill" : "play.circle.fill") {
                            model.togglePlayback()
                        }
                        .font(.title2)
                        .disabled(model.player == nil)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityValue(model.isPlaying ? "正在播放" : "已暂停")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .accessibilityIdentifier(accessibilityIdentifier)
            .overlay(alignment: .top) {
                if model.buffering { ProgressView("缓冲中").padding().background(.regularMaterial, in: Capsule()) }
            }
            .navigationTitle(kind == .video ? "视频" : "音频")
            .platformInlineNavigationTitle()
            .duoDisableVerticalBar()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task(id: attempt) {
            problem = nil
            let outcome: LocalMediaPlayerModel.PrepareOutcome
            if let downloaded {
                outcome = await model.prepare(downloaded, contentType: contentType)
            } else {
                do {
                    guard let contentType, let session = try await stream?() else {
                        problem = "此资源需要下载完整文件后播放。"
                        return
                    }
                    outcome = await model.prepareStream(session, contentType: contentType)
                } catch is CancellationError { return }
                catch { problem = "请检查网络连接及文件访问权限。"; return }
            }
            guard !Task.isCancelled else { model.stop(); return }
            switch outcome {
            case .unavailable:
                onUnavailable(); dismiss()
            case .ready:
                if scenePhase == .active { model.play() }
            case .failed: problem = "当前格式无法播放。"
            case .cancelled: break
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.resume() } else { model.suspend() }
        }
        .onDisappear { model.stop() }
    }

    private var videoTabletopControls: some View {
        VStack(spacing: 16) {
            Text("悬停播放控制")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 28) {
                Button {
                    model.seek(by: -10)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title2)
                        .frame(width: 48, height: 48)
                }
                .accessibilityLabel("快退 10 秒")

                Button {
                    model.togglePlayback()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 44))
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel(model.isPlaying ? "暂停视频" : "播放视频")

                Button {
                    model.seek(by: 10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.title2)
                        .frame(width: 48, height: 48)
                }
                .accessibilityLabel("快进 10 秒")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial)
    }
}

/// A system share has a file lifetime independent from the source list row.
