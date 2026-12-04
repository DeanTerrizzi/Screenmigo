import Foundation
import os

/// Recent log lines, shown in the app's "Activity" section.
final class LogStore: ObservableObject {
    static let shared = LogStore()

    @Published private(set) var lines: [String] = []
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func append(_ line: String) {
        let now = Date()
        DispatchQueue.main.async {
            self.lines.append("\(self.formatter.string(from: now))  \(line)")
            if self.lines.count > 250 {
                self.lines.removeFirst(self.lines.count - 250)
            }
        }
    }
}

enum Log {
    private static let logger = Logger(subsystem: "com.screenmigo.app", category: "app")

    static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        LogStore.shared.append(message)
        print(message)
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        LogStore.shared.append("⚠︎ " + message)
        print("ERROR: " + message)
    }

    static func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
        if ProcessInfo.processInfo.environment["SCREENMIGO_DEBUG"] != nil {
            print("debug: " + message)
        }
    }
}
