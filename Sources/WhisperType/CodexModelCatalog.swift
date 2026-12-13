import Darwin
import Foundation

/// Reads the signed-in Codex CLI's picker list without starting a model turn.
enum CodexModelCatalog {
    static func fetch() async -> [String] {
        guard let executable = CLILocator.find("codex") else { return [] }
        return await Task.detached(priority: .utility) {
            fetchBlocking(executable: executable)
        }.value
    }

    static func parse(_ line: String) -> [String]? {
        guard let data = line.data(using: .utf8),
              let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              response["id"] as? Int == 6 else { return nil }
        guard let result = response["result"] as? [String: Any],
              let models = result["data"] as? [[String: Any]] else { return [] }
        return models.compactMap { entry in
            guard entry["hidden"] as? Bool != true else { return nil }
            if let inputs = entry["inputModalities"] as? [String], !inputs.contains("text") { return nil }
            return entry["model"] as? String
        }
    }

    private static func fetchBlocking(executable: String) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        let requests = [
            #"{"method":"initialize","id":0,"params":{"clientInfo":{"name":"tinyVoice","title":"tinyVoice","version":"1"}}}"#,
            #"{"method":"initialized","params":{}}"#,
            #"{"method":"model/list","id":6,"params":{"limit":100,"includeHidden":false}}"#
        ].joined(separator: "\n") + "\n"
        input.fileHandleForWriting.write(Data(requests.utf8))

        var pending = Data()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(max(1, deadline.timeIntervalSinceNow * 1_000))
            guard Darwin.poll(&descriptor, 1, milliseconds) > 0 else { break }
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { break }
            pending.append(chunk)
            guard pending.count <= 1_048_576 else { break }
            while let end = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[..<end], as: UTF8.self)
                pending.removeSubrange(...end)
                if let models = parse(line) { return models }
            }
        }
        return []
    }
}
