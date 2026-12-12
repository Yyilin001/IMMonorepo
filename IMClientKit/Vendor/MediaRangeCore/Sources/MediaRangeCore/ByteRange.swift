import Foundation

public enum ByteRange: Equatable, Sendable {
    case none
    case bounded(start: UInt64, end: UInt64)
    case openEnded(start: UInt64)
    case suffix(length: UInt64)
    case unsupported(String)

    public static func parse(header: String?) -> ByteRange {
        guard let rangeString = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              rangeString.hasPrefix("bytes=") else {
            return .none
        }

        let rangeValue = String(rangeString.dropFirst(6))
        if rangeValue.contains(",") {
            return .unsupported(rangeString)
        }

        let parts = rangeValue.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return .unsupported(rangeString)
        }

        let startPart = parts[0]
        let endPart = parts[1]

        if startPart.isEmpty {
            guard let length = UInt64(endPart), length > 0 else {
                return .unsupported(rangeString)
            }
            return .suffix(length: length)
        }

        guard let start = UInt64(startPart) else {
            return .unsupported(rangeString)
        }

        if endPart.isEmpty {
            return .openEnded(start: start)
        }

        guard let end = UInt64(endPart), end >= start else {
            return .unsupported(rangeString)
        }

        return .bounded(start: start, end: end)
    }

    public var isUnsupported: Bool {
        if case .unsupported = self {
            return true
        }
        return false
    }
}


public struct ValidFragment: Codable, Equatable, Sendable {
    public let start: UInt64
    public let end: UInt64
    public init(start: UInt64, end: UInt64) { self.start = start; self.end = end }
}

/// Normalized half-open intervals. Invalid or empty fragments never provide coverage.
public struct FragmentSet: Equatable, Sendable {
    public private(set) var fragments: [ValidFragment]

    public init(_ fragments: [ValidFragment] = []) {
        self.fragments = []
        for fragment in fragments.sorted(by: { $0.start < $1.start }) where fragment.end > fragment.start {
            if let last = self.fragments.last, fragment.start <= last.end {
                self.fragments[self.fragments.count - 1] = .init(start: last.start, end: max(last.end, fragment.end))
            } else { self.fragments.append(fragment) }
        }
    }

    public func contains(start: UInt64, exclusiveEnd: UInt64) -> Bool {
        guard exclusiveEnd >= start else { return false }
        return exclusiveEnd == start || fragments.contains { $0.start <= start && $0.end >= exclusiveEnd }
    }

    public mutating func insert(_ fragment: ValidFragment) {
        self = Self(fragments + [fragment])
    }

    public func missing(in requested: Range<UInt64>) -> [Range<UInt64>] {
        var result = [Range<UInt64>]()
        var cursor = requested.lowerBound
        for fragment in fragments where fragment.end > cursor {
            guard fragment.start < requested.upperBound else { break }
            if fragment.start > cursor { result.append(cursor..<fragment.start) }
            cursor = fragment.end
            if cursor >= requested.upperBound { break }
        }
        if cursor < requested.upperBound { result.append(cursor..<requested.upperBound) }
        return result
    }
}
