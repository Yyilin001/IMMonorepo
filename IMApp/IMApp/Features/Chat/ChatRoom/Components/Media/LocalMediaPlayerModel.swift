import AVFoundation
import Foundation
import Observation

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

    func prepare(_ downloaded: DownloadedConversationMedia) async -> PrepareOutcome {
        do {
            let lease = try await downloaded.borrowFile()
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

    func togglePlayback() {
        guard let player else { return }
        if isPlaying {
            player.pause()
        } else {
            player.play()
        }
        isPlaying.toggle()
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
