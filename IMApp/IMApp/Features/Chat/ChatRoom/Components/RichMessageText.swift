import Foundation
import IMClientKit
import IMCore
import SwiftUI

struct RichMessageText: View {
    let text: String
    let entities: [MessageEntity]

    var body: some View {
        Text(attributedText)
    }

    private var attributedText: AttributedString {
        var value = AttributedString(text)
        for entity in entities {
            let range = NSRange(location: entity.offsetUTF16, length: entity.lengthUTF16)
            guard let stringRange = Range(range, in: text),
                  let attributedRange = Range(stringRange, in: value)
            else { continue }
            switch entity.kind {
            case .bold:
                value[attributedRange].font = .body.bold()
            case .italic:
                value[attributedRange].font = .body.italic()
            case .code, .preformatted:
                value[attributedRange].font = .system(.body, design: .monospaced)
            case .link:
                value[attributedRange].link = entity.linkURL
                value[attributedRange].foregroundColor = .blue
            case .underline, .strikethrough, .spoiler:
                // The canonical entity still synchronizes on platforms where
                // the native text renderer has no matching visual style.
                break
            }
        }
        return value
    }
}

/// 让原本只能长按触发的消息操作也能通过 VoiceOver 转子访问。
///
