import Foundation
import Testing
@testable import IMCore

@Suite("rich message content")
struct RichMessageContentTests {
    @Test
    func summarizesTextAndAttachmentsWithoutExposingWithdrawnContent() {
        let text = MessageBody.text("带附件的正文", entities: [])
        let empty = MessageBody.text("", entities: [])
        #expect(text.summary(hasAttachments: true) == .text("带附件的正文"))
        #expect(text.summary(hasAttachments: true, isWithdrawn: true) == .withdrawn)
        #expect(empty.summary(hasAttachments: true) == .attachment)
        #expect(empty.summary(hasAttachments: false) == .empty)
        #expect(text.searchableText == "带附件的正文")
    }

    @Test("UTF-16 entities preserve emoji boundaries and reject unsafe links")
    func validatesUTF16RangesAndLinkPolicy() throws {
        let text = "Hi 👋 link"
        let entity = try MessageEntity(offsetUTF16: 6, lengthUTF16: 4, kind: .bold)
        try RichMessageContent.validate(text: text, entities: [entity])

        #expect(throws: RichMessageContentError.invalidEntity) {
            try RichMessageContent.validate(text: text, entities: [try .init(offsetUTF16: 4, lengthUTF16: 1, kind: .italic)])
        }
        #expect(throws: RichMessageContentError.invalidEntity) {
            try MessageEntity(offsetUTF16: 0, lengthUTF16: 2, kind: .link, linkURL: URL(string: "javascript:alert(1)"))
        }
    }
}
