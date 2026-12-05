import Foundation

/// Opt-in, same-host diagnostic for a synthetic benchmark. Sample by UUID prefix
/// so every process selects the same rooms without a registry or wire changes.
package enum V2BenchmarkDeliveryTrace {
    private static let file: FileHandle? = {
        guard let dir = ProcessInfo.processInfo.environment["IMV2_BENCH_DELIVERY_TRACE_DIR"] else { return nil }
        let path = URL(fileURLWithPath: dir).appendingPathComponent("delivery-\(ProcessInfo.processInfo.processIdentifier).tsv")
        guard FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return nil }
        return try? FileHandle(forWritingTo: path)
    }()

    package static var enabled: Bool { file != nil }

    package static func samples(_ room: String) -> Bool {
        guard enabled else { return false }
        return room.utf8.starts(with: [48, 48])
    }

    // Synthetic fixture identifiers only. Each record is one short write to a
    // process-private file. No bodies, access tokens or production metrics labels.
    package static func record(_ stage: String, _ room: String, _ sequence: UInt64, _ identity: @autoclosure () -> String = "-") {
        guard samples(room), let file else { return }
        let us = Int64(Date().timeIntervalSince1970 * 1_000_000)
        let line = "\(us)\t\(stage)\t\(room)\t\(sequence)\t\(identity())\n"
        try? file.write(contentsOf: Data(line.utf8))
    }
}
