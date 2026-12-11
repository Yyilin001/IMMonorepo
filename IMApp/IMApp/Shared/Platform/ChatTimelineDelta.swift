import Foundation

/// Platform-neutral classification of structural changes between two timeline row snapshots.
/// Both UIKit (`UICollectionView`) and AppKit (`NSTableView`) execute the exact same 5 cases.
enum ChatTimelineStructuralUpdate: Equatable {
    /// Row IDs did not change; cell updates are handled in-place by `@Observable` row nodes.
    case contentOnly
    /// First non-empty population or explicit jump-to-latest; snap directly to bottom.
    case snapToBottom
    /// Pure tail append of one or more newer messages (`oldCount..<newCount`).
    case appendBottom(oldCount: Int, newCount: Int)
    /// Pure head prepend of older history (`0..<(newCount - oldCount)`).
    case prependTop(oldCount: Int, newCount: Int)
    /// Sliding window trim, deletion, or arbitrary jump; preserve the first visible anchor row.
    case reanchor

    static func classify(
        previous: [String],
        next: [String],
        hasCompletedInitialScroll: Bool,
        isHistoricalMode: Bool
    ) -> ChatTimelineStructuralUpdate {
        if previous == next {
            return .contentOnly
        }
        if !hasCompletedInitialScroll || previous.isEmpty {
            return isHistoricalMode ? .reanchor : .snapToBottom
        }
        let oldCount = previous.count
        let newCount = next.count
        if newCount > oldCount,
           previous.first == next.first,
           previous.last == next[oldCount - 1]
        {
            return .appendBottom(oldCount: oldCount, newCount: newCount)
        }
        if newCount > oldCount,
           previous.last == next.last,
           previous.first == next[newCount - oldCount]
        {
            return .prependTop(oldCount: oldCount, newCount: newCount)
        }
        return .reanchor
    }
}
