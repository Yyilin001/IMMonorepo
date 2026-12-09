import IMServerContracts
import Foundation
import Logging
import IMActorContracts

public enum SendPathTraceLogging {
    /// Detailed diagnostics are opt-in. A nil collection removes the sink and
    /// avoids allocating per-message spans on normal production paths.
    public static func install(logger: Logger = Logger(label: "im.send.path"),
                               collection: SendPathTrace.Collection? = nil) {
        guard let collection else {
            SendPathTrace.installSink(nil)
            return
        }
        SendPathTrace.installSink({ snapshot in
            let slow = snapshot.durationMilliseconds >= 100
            let sampled = snapshot.operations.contains { UUID(uuidString: $0)?.uuid.0 ?? 1 < 4 }
            let maintenance = snapshot.segment == "host_maintenance" && snapshot.durationMilliseconds >= 10
            guard slow || sampled || maintenance, let data = try? ServerJSON.encode(snapshot),
                  let spans = String(data: data, encoding: .utf8) else { return }
            logger.log(level: slow ? .warning : .notice, "Send path trace",
                       metadata: ["send_path": .string(spans)])
        }, collection: collection)
    }
}
