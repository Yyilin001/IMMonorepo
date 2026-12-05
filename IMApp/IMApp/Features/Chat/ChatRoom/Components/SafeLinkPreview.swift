import Foundation
import SwiftUI

struct SafeLinkPreview: View {
    let url: URL
    let messageID: String

    var body: some View {
        Link(destination: url) {
            Label(url.host ?? "网页链接", systemImage: "link")
                .lineLimit(1)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel("打开链接：\(url.host ?? "网页链接")")
        .accessibilityHint("将在系统浏览器中打开；不会自动加载网页预览")
        .accessibilityIdentifier("im.message.link.\(messageID).\(url.host ?? "unknown")")
    }
}
