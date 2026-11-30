import Foundation
#if canImport(OSLog)
import OSLog
#endif

/// One line per step of an automatic run (loop events, round results, profile switches, heartbeats),
/// so a headless run can be followed and debugged from its log file alone.
enum RunLog {
    private static let logger = Logger(subsystem: "local.phonefarm.mac", category: "Run")

    static func info(_ message: String) { logger.info("\(message, privacy: .public)") }
    static func error(_ message: String) { logger.error("\(message, privacy: .public)") }

    /// Open file descriptors of this process (Linux only), to catch a leak long before the 1024 limit.
    static var openFiles: Int? {
        (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd"))?.count
    }

    /// The name of an enum case without its associated values, e.g. "waiting".
    static func caseName(_ value: Any) -> String {
        String(String(describing: value).prefix { $0 != "(" })
    }
}
