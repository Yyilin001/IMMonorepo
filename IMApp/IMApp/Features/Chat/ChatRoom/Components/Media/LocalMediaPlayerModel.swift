import AVFoundation
import IMClientKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// Owns the file lease and AVPlayer lifecycle for the local media player sheet.
/// The View only reacts to scene phase and renders `player`/`isPlaying`.
@MainActor
@Observable
final class LocalMediaPlayerModel {
    enum PrepareOutcome: Equatable {
        case ready
        case unavailable
        case cancelled
        case failed
    }

    private(set) var player: AVPlayer?
    private(set) var isPlaying = false
    private(set) var buffering = false
    private(set) var failed = false
    @ObservationIgnored private var loader: MediaAssetLoader?
    @ObservationIgnored private var accessTask: Task<Void, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var resumePlaying = false
    @ObservationIgnored private var suspended = false

    @ObservationIgnored
    private var lease: ConversationMediaFileLease?

    func prepare(_ downloaded: DownloadedConversationMedia, contentType: String? = nil) async -> PrepareOutcome {
        do {
            let original = try await downloaded.borrowFile()
            let lease: ConversationMediaFileLease
            if let contentType,
               let ext = UTType(mimeType: contentType)?.preferredFilenameExtension?.lowercased(),
               !ext.isEmpty,
               let presented = try? await original.forPresentation(fileExtension: ext) {
                await original.release()
                lease = presented
            } else {
                lease = original
            }
            guard !Task.isCancelled else {
                await lease.release()
                return .cancelled
            }
            stop()
            self.lease = lease
            install(AVPlayer(url: lease.fileURL))
            return .ready
        } catch is CancellationError {
            return .cancelled
        } catch MediaFileAccessError.unavailable {
            return .unavailable
        } catch {
            return .failed
        }
    }

    func prepareStream(_ session: ResourcePlaybackSession, contentType: String) async -> PrepareOutcome {
        do {
            try Task.checkCancellation()
            let source = try MediaAssetLoader(session: session, contentType: contentType)
            stop()
            loader = source
            let item = AVPlayerItem(asset: source.asset)
            item.preferredForwardBufferDuration = 6
            install(AVPlayer(playerItem: item))
            accessTask = Task { [weak self] in
                for await _ in session.invalidated {
                    guard !Task.isCancelled else { return }
                    self?.stop()
                    self?.failed = true
                }
            }
            return .ready
        } catch {
            await session.close()
            return Task.isCancelled ? .cancelled : .failed
        }
    }

    private func install(_ player: AVPlayer) {
        self.player = player
        failed = false
        statusTask = Task { [weak self, weak player] in
            while !Task.isCancelled {
                guard let player, let item = player.currentItem else { return }
                self?.isPlaying = player.timeControlStatus == .playing
                self?.buffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                if item.status == .failed || player.status == .failed {
                    self?.stop()
                    self?.failed = true
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func suspend() {
        guard !suspended else { return }
        suspended = true
        resumePlaying = player?.timeControlStatus == .playing || player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
        player?.pause()
        isPlaying = false
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        if resumePlaying { play() }
    }

    func play() {
        guard let player else { return }
        if let item = player.currentItem, item.duration.isNumeric, item.currentTime() >= item.duration {
            player.seek(to: .zero)
        }
        player.play()
        isPlaying = true
    }

    func togglePlayback() {
        guard let player else { return }
        if player.timeControlStatus != .paused {
            player.pause()
            isPlaying = false
        } else {
            play()
        }
    }

    func seek(by deltaSeconds: Double) {
        guard let player else { return }
        let current = CMTimeGetSeconds(player.currentTime())
        guard current.isFinite else { return }
        let targetSeconds = max(0, current + deltaSeconds)
        let target = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stop() {
        statusTask?.cancel()
        statusTask = nil
        accessTask?.cancel()
        accessTask = nil
        loader?.stop()
        loader = nil
        suspended = false
        resumePlaying = false
        buffering = false
        player?.pause()
        player?.currentItem?.asset.cancelLoading()
        player?.replaceCurrentItem(with: nil)
        isPlaying = false
        player = nil
        let released = lease
        lease = nil
        Task { await released?.release() }
    }
}
