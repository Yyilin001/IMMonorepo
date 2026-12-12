import Foundation
import IMCore

public protocol ResourceCapabilityReading: Sendable {
    func capabilities() async throws -> ResourceCapabilities
}

public enum ResourceCapabilityError: Error, Equatable, Sendable {
    case usageUnavailable, fileTooLarge(maximumBytes: Int64), uploadModeUnavailable
}

/// Account-owned advisory admission. Unknown/offline capabilities never prevent a
/// durable draft from being saved. The owner API remains the allocation authority.
public actor ResourceCapabilitiesCache {
    private let reader: any ResourceCapabilityReading
    private var value: ResourceCapabilities?
    private var validUntil: ContinuousClock.Instant?
    private var retryAfter: ContinuousClock.Instant?
    private var refreshing = false
    private var closed = false

    public init(reader: any ResourceCapabilityReading) { self.reader = reader }

    public func refreshIfNeeded() async throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        let now = ContinuousClock.now
        guard !refreshing, retryAfter.map({ $0 <= now }) ?? true,
              validUntil.map({ $0 <= now }) ?? true else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let current = try await reader.capabilities()
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            value = current; validUntil = ContinuousClock.now.advanced(by: .seconds(60)); retryAfter = nil
        } catch is CancellationError { throw CancellationError() }
        catch { retryAfter = ContinuousClock.now.advanced(by: .seconds(30)) }
    }

    public func validateNewUpload(_ request: ResourceUploadRequest) throws {
        guard !closed else { throw CancellationError() }
        guard let value, let validUntil, validUntil > ContinuousClock.now else { return }
        guard let limit = value.maximumUploadBytes(for: .init(request.usage), contentType: request.contentType)
        else { throw ResourceCapabilityError.usageUnavailable }
        guard request.byteCount <= limit else { throw ResourceCapabilityError.fileTooLarge(maximumBytes: limit) }
        guard value.uploadModes.contains(where: request.clientModes.contains) else { throw ResourceCapabilityError.uploadModeUnavailable }
    }

    func multipartLayout(for request: ResourceUploadRequest) -> (width: Int64, limit: Int)? {
        guard !closed, let value, let validUntil, validUntil > ContinuousClock.now,
              value.uploadModes.first(where: request.clientModes.contains) == .httpPartPut,
              let width = value.uploadPartBytes, width > 0, request.byteCount > width,
              (request.byteCount - 1) / width < Int64(value.maximumParts) else { return nil }
        return (width, value.maximumTargetBatch)
    }

    public func allowsBackground() -> Bool {
        guard !closed, let validUntil, validUntil > ContinuousClock.now else { return false }
        return value?.backgroundTransfer == true
    }

    public func close() { closed = true; value = nil; validUntil = nil }
}
