import Foundation
import Testing
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

@Suite("System byte observations require an exact adopted mapping")
struct ResourceNativeProgressTests {
    @Test func directionsKeepSameUUIDSeparateAndDoNotTreatBytesAsCompletion() {
        let job = UUID(), a = UUID(), b = UUID(), now = Date()
        let bindings: [ResourceNativeProgressBinding] = [
            .init(transfer: .upload(job), mapping: a, identifier: 1, expectedBytes: 10, expiresAt: now.addingTimeInterval(60)),
            .init(transfer: .download(job), mapping: b, identifier: 2, expectedBytes: 20, expiresAt: now.addingTimeInterval(60))]
        let values = ResourceNativeProgress.snapshot(bindings: bindings,
            tasks: [.init(identifier: 1, mappingID: a, sentBytes: 10, receivedBytes: 100), .init(identifier: 2, mappingID: b, sentBytes: 200, receivedBytes: 7)], now: now)
        #expect(values[.upload(job)]?.transferredBytes == 10 && values[.upload(job)]?.attemptID == a)
        #expect(values[.download(job)]?.transferredBytes == 7 && values[.download(job)]?.expectedBytes == 20)
    }

    @Test func unmatchedUnknownInvalidExpiredAndDuplicateObservationsAreOmitted() {
        let now = Date(), job = UUID(), mapping = UUID()
        let binding = ResourceNativeProgressBinding(transfer: .download(job), mapping: mapping, identifier: 1, expectedBytes: 10, expiresAt: now.addingTimeInterval(60))
        let invalid: [BackgroundSystemTask] = [
            .init(identifier: 2, mappingID: mapping, receivedBytes: 4),
            .init(identifier: 1, mappingID: UUID(), receivedBytes: 4),
            .init(identifier: 1, mappingID: nil, receivedBytes: 4),
            .init(identifier: 1, mappingID: mapping),
            .init(identifier: 1, mappingID: mapping, receivedBytes: -1),
            .init(identifier: 1, mappingID: mapping, receivedBytes: 11)]
        for task in invalid { #expect(ResourceNativeProgress.snapshot(bindings: [binding], tasks: [task], now: now).isEmpty) }
        let valid = BackgroundSystemTask(identifier: 1, mappingID: mapping, receivedBytes: 5)
        #expect(ResourceNativeProgress.snapshot(bindings: [binding], tasks: [valid, valid], now: now).isEmpty)
        #expect(ResourceNativeProgress.snapshot(bindings: [binding, binding], tasks: [valid], now: now).isEmpty)
        #expect(ResourceNativeProgress.snapshot(bindings: [binding], tasks: [valid], now: now.addingTimeInterval(60)).isEmpty)
        #expect(ResourceNativeProgress.snapshot(bindings: [], tasks: [valid], now: now).isEmpty)
        #expect(ResourceNativeProgress.snapshot(bindings: [binding], tasks: Array(repeating: valid, count: 65), now: now).isEmpty)
    }
}
