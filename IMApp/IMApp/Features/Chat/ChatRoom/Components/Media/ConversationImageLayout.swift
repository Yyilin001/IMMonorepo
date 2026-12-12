import IMClientKit
import IMCore
import SwiftUI

struct ConversationImageLayout: Layout {
    static let defaultWidth: CGFloat = 220
    static let defaultMaxHeight: CGFloat = 320
    static let minHeight: CGFloat = 80

    let dimensions: LocalResourceImageDimensions?
    var maxHeight: CGFloat = defaultMaxHeight

    static func size(
        dimensions: LocalResourceImageDimensions?,
        availableWidth: CGFloat = defaultWidth,
        maxHeight: CGFloat = defaultMaxHeight
    ) -> CGSize {
        let width = min(defaultWidth, availableWidth.isFinite ? max(1, availableWidth) : defaultWidth)
        let ratio = dimensions.map { CGFloat($0.width) / CGFloat($0.height) } ?? (4.0 / 3.0)
        let clampedMaxHeight = maxHeight.isFinite ? max(1, maxHeight) : defaultMaxHeight
        let naturalHeight = width / max(0.01, ratio)
        let floorHeight = min(minHeight, clampedMaxHeight)
        let height = min(clampedMaxHeight, max(floorHeight, naturalHeight))
        return .init(width: width, height: height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        Self.size(dimensions: dimensions, availableWidth: proposal.width ?? Self.defaultWidth, maxHeight: maxHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: .init(bounds.size)) }
    }
}
