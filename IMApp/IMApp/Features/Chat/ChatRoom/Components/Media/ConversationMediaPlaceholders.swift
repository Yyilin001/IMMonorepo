import IMClientKit
import IMCore
import SwiftUI

struct ConversationMediaPlaceholder: View {
    var systemImage = "photo"

    var body: some View {
        Image(systemName: systemImage)
            .font(.title2)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.secondary.opacity(0.12))
            .accessibilityLabel("图片占位")
    }
}

/// Not knowing whether an authorized local copy exists is a lookup phase, not
/// a cache miss. Every phase keeps the same image-shaped, text-free surface.
struct ConversationImageAvailabilityPlaceholder: View {
    enum Availability: CaseIterable { case checkingCache, needsDownload, retry }
    let availability: Availability
    let download: () -> Void

    var body: some View {
        if availability == .checkingCache {
            ConversationMediaPlaceholder()
                .accessibilityLabel("正在读取本机图片")
        } else {
            Button(action: download) {
                ConversationMediaPlaceholder()
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: availability == .retry ? "arrow.clockwise.circle.fill" : "arrow.down.circle.fill")
                            .font(.title2)
                            .padding(10)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(availability == .retry ? "重新下载图片" : "下载图片")
            .accessibilityHint("下载完成后可点击查看大图")
        }
    }
}

/// The viewer owns decoded pixels only. File access stays in the existing lease
