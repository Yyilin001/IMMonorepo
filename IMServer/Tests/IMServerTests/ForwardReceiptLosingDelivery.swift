@testable import IMServerContracts

/// Target commits normally, but the source never receives the terminal ACK.
struct ForwardReceiptLosingDelivery: ForwardExportDelivering {
    let target: ForwardImportEndpoint

    func deliver(_ export: ForwardExport) async throws -> ForwardTerminalReceipt? {
        guard try await target.deliver(export) != nil else { return nil }
        throw ForwardDeliveryError.targetUnavailable
    }
}
