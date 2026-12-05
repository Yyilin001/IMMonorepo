import IMClientKit
import IMCore
import SwiftUI
import UIKit

struct ConversationImageLayout: Layout {
    let dimensions: LocalResourceImageDimensions?

    static func size(dimensions: LocalResourceImageDimensions?, availableWidth: CGFloat = 260) -> CGSize {
        let width = min(260, availableWidth.isFinite ? max(1, availableWidth) : 260)
        let ratio = dimensions.map { CGFloat($0.width) / CGFloat($0.height) } ?? (4.0 / 3.0)
        let height = min(320, width / ratio)
        return .init(width: height * ratio, height: height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        Self.size(dimensions: dimensions, availableWidth: proposal.width ?? 260)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: .init(bounds.size)) }
    }
}
