import Foundation

/// Durable record of what was said and what was pasted.
///
/// The debug log lives in /tmp and disappears on restart, which is fine for
/// debugging and useless as teaching material. This file sits next to the
/// recordings, survives reboots, and is the only input the glossary teacher
/// needs.
enum TranscriptLog {

    struct Entry: Codable {
        let date: Date
        let raw: String
        let corrected: String
    }

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AED Whisper", isDirectory: true)
        return base.appendingPathComponent("transcripts.jsonl")
    }

    /// Two weeks is enough material for the teacher and small enough to never
    /// become a storage question: a busy day is a few dozen kilobytes.
    static let retention: TimeInterval = 14 * 24 * 3600

    static func append(raw: String, corrected: String, now: Date = Date()) {
        let entry = Entry(date: now, raw: raw, corrected: corrected)
        guard let line = try? JSONEncoder().encode(entry),
              let text = String(data: line, encoding: .utf8)
        else {
            return
        }

        let url = fileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let payload = Data((text + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: payload)
        } else {
            try? payload.write(to: url)
        }
    }

    static func entries(since: Date, now: Date = Date()) -> [Entry] {
        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return contents
            .split(separator: "\n")
            .compactMap { line in try? decoder.decode(Entry.self, from: Data(line.utf8)) }
            .filter { $0.date >= since && $0.date <= now.addingTimeInterval(60) }
    }

    /// Drops entries older than the retention window. Cheap enough to run on
    /// every teaching pass and never on the dictation path.
    static func prune(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-retention)
        let kept = entries(since: cutoff, now: now)
        guard let encoder = try? kept.map({ entry -> String in
            let data = try JSONEncoder().encode(entry)
            return String(data: data, encoding: .utf8) ?? ""
        }) else {
            return
        }
        let text = encoder.filter { !$0.isEmpty }.joined(separator: "\n")
        try? Data((text.isEmpty ? "" : text + "\n").utf8).write(to: fileURL)
    }
}
