import AVFoundation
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
            player = AVPlayer(url: lease.fileURL)
            return .ready
        } catch is CancellationError {
            return .cancelled
        } catch MediaFileAccessError.unavailable {
            return .unavailable
        } catch {
            return .failed
        }
    }

    func play() {
        guard let player else { return }
        player.play()
        isPlaying = true
    }

    func togglePlayback() {
        guard let player else { return }
        if player.timeControlStatus == .playing || isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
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
