import Foundation

/// How long a meeting's audio stays on disk (31 October). The digest - the
/// manifest, `summary.md`, `transcript.jsonl`, `segments.jsonl`, the voice
/// prints - stays forever; only the `audio/` folder of a finished,
/// transcribed meeting goes, and it goes to the Trash under the meeting's
/// own name, never deleted outright. Measured before this existed: the data
/// folder was 3.0 GB, of which 2.9 GB was `Meetings/` (67 meetings, 8 670
/// wav chunks), while a meeting's digest is tens of KB.
enum MeetingAudioRetentionSettings {
    static let key = "meeting.audioRetention.months.v1"
    /// The owner's pick of 31 October: three months.
    static let defaultMonths = 3
    static let choices = [1, 2, 3]

    /// Months to keep, or nil for "forever".
    static func months(defaults: UserDefaults = .standard) -> Int? {
        guard let stored = defaults.object(forKey: key) as? Int else { return defaultMonths }
        return stored > 0 ? stored : nil
    }

    static func setMonths(_ months: Int?, defaults: UserDefaults = .standard) {
        defaults.set(months ?? 0, forKey: key)
    }

    static func label(for months: Int?) -> String {
        guard let months else { return "forever" }
        return months == 1 ? "1 month" : "\(months) months"
    }
}

struct MeetingAudioRetention {
    enum Verdict: Equatable {
        /// Ended before the cutoff and the digest exists: the audio goes.
        case retire
        /// Ended after the cutoff.
        case fresh
        /// No `endedAt`: still recording, or killed mid-meeting and not yet recovered.
        case unfinished
        /// Nothing was ever transcribed: the audio is the only record, it stays.
        case noDigest
        /// No audio folder left.
        case noAudio
        /// No readable manifest: not a meeting.
        case unreadable
    }

    struct Report: Equatable {
        let months: Int
        var retired: [String] = []
        var retiredBytes: Int64 = 0
        var fresh = 0
        var unfinished: [String] = []
        var noDigest: [String] = []
        var failed: [String] = []

        var summary: String {
            let megabytes = Int(retiredBytes / 1_048_576)
            return "\(MeetingAudioRetentionSettings.label(for: months)): retired \(retired.count) meetings, \(megabytes) MB to the Trash; "
                + "kept \(fresh) fresh, \(unfinished.count) unfinished, \(noDigest.count) without a transcript; \(failed.count) failed"
        }
    }

    /// Written next to the digest when the audio goes, so a later reader
    /// can tell "retired by the rule on <date>" from "never recorded".
    static let markerName = "audio-retired.json"

    static func cutoff(months: Int, now: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar.date(byAdding: .month, value: -months, to: now) ?? now
    }

    /// A transcript or segments file with bytes in it, or a summary with
    /// more than one line: a one-line summary is a placeholder ("No speech
    /// was transcribed."), a real one carries the dialogue or the notes.
    static func hasDigest(in directory: URL, fileManager: FileManager = .default) -> Bool {
        for name in ["segments.jsonl", "transcript.jsonl"] {
            let size = (try? directory.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if size > 0 { return true }
        }
        guard let summary = try? String(contentsOf: directory.appendingPathComponent("summary.md"), encoding: .utf8) else {
            return false
        }
        let lines = summary.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return lines.count >= 2
    }

    /// `audio/`, or the renamed folder a failed earlier sweep left behind.
    static func audioFolder(forMeetingID meetingID: String, in directory: URL, fileManager: FileManager = .default) -> URL? {
        for name in ["audio", "\(meetingID)-audio"] {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue { return url }
        }
        return nil
    }

    static func verdict(meetingID: String, store: MeetingStore, cutoff: Date, fileManager: FileManager = .default) -> Verdict {
        guard let session = store.session(forMeetingID: meetingID) else { return .unreadable }
        guard let endedAt = session.endedAt else { return .unfinished }
        let directory = store.directory(forMeetingID: meetingID)
        guard audioFolder(forMeetingID: meetingID, in: directory, fileManager: fileManager) != nil else { return .noAudio }
        guard endedAt < cutoff else { return .fresh }
        guard hasDigest(in: directory, fileManager: fileManager) else { return .noDigest }
        return .retire
    }

    /// Moves the audio of every meeting that ended more than `months` ago to
    /// the Trash (or wherever `retire` puts it), renamed `<meeting id>-audio`
    /// first so the Trash says which meeting it was, and writes
    /// `audio-retired.json` next to the digest. A meeting without `endedAt`,
    /// without a digest, or the one `activeMeetingID` names is never touched.
    @discardableResult
    static func sweep(
        store: MeetingStore,
        months: Int,
        now: Date = Date(),
        activeMeetingID: String? = nil,
        fileManager: FileManager = .default,
        retire: (URL) throws -> Void = trash
    ) -> Report {
        var report = Report(months: months)
        let cutoff = cutoff(months: months, now: now)
        for meetingID in store.allMeetingIDs() where meetingID != activeMeetingID {
            switch verdict(meetingID: meetingID, store: store, cutoff: cutoff, fileManager: fileManager) {
            case .fresh:
                report.fresh += 1
            case .unfinished:
                report.unfinished.append(meetingID)
            case .noDigest:
                report.noDigest.append(meetingID)
            case .noAudio, .unreadable:
                continue
            case .retire:
                let directory = store.directory(forMeetingID: meetingID)
                guard let folder = audioFolder(forMeetingID: meetingID, in: directory, fileManager: fileManager) else { continue }
                let renamed = directory.appendingPathComponent("\(meetingID)-audio", isDirectory: true)
                let bytes = directorySize(folder, fileManager: fileManager)
                do {
                    if folder != renamed { try fileManager.moveItem(at: folder, to: renamed) }
                    try retire(renamed)
                    let marker: [String: Any] = [
                        "retiredAt": ISO8601DateFormatter().string(from: now),
                        "months": months,
                        "bytes": bytes
                    ]
                    let data = try JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys])
                    try data.write(to: directory.appendingPathComponent(markerName))
                    report.retired.append(meetingID)
                    report.retiredBytes += bytes
                } catch {
                    report.failed.append("\(meetingID): \(error.localizedDescription)")
                }
            }
        }
        return report
    }

    /// The Trash, so the owner can bring a meeting's audio back; space
    /// returns when he empties it.
    static func trash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    static func directorySize(_ url: URL, fileManager: FileManager = .default) -> Int64 {
        guard let files = fileManager.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in files {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }
}
