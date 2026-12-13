import Foundation
import os

final class DebugLogger {
    static let shared = DebugLogger()
    static let isRunningUnderXCTest =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil

    private let osLog = Logger(subsystem: "com.aed.whisper", category: "app")
    /// Tests write to their own file. On 7 September the suite's own lines
    /// ("learned meeting toggle ⇧⌘J", "meeting toggle keyCode=46") landed in
    /// the app's log while the owner's real key presses were being read
    /// from it, and were taken for his.
    /// Where this process's lines go. Tests read it back through this,
    /// never through a typed path.
    let fileURL = URL(fileURLWithPath:
        DebugLogger.isRunningUnderXCTest
            ? "/tmp/whisper_debug-tests.log" : "/tmp/whisper_debug.log")
    private let queue = DispatchQueue(label: "com.aed.whisper.logger", qos: .utility)
    private var fileHandle: FileHandle?

    private init() {
        queue.async { [self] in
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
            fileHandle = try? FileHandle(forWritingTo: fileURL)
            fileHandle?.seekToEndOfFile()
        }
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS 'UTC'"
        return f
    }()

    func log(_ message: String, source: String = "App") {
        // Milliseconds, because a one-second log could not tell a 0.3 s key
        // hold from a 1.0 s one on 3 September, and that was the question.
        let stamp = Self.stampFormatter.string(from: Date())
        let line = "[\(stamp)] \(source): \(message)\n"
        osLog.debug("\(source, privacy: .public): \(message, privacy: .public)")
        guard let data = line.data(using: .utf8) else { return }
        queue.async { [self] in
            fileHandle?.write(data)
        }
    }

    deinit {
        try? fileHandle?.close()
    }
}
