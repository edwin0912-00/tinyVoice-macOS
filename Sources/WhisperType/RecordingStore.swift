import Foundation

final class RecordingStore {
    private static let lastFailedPathKey = "recording.lastFailedPath"

    let directory: URL
    private let defaults: UserDefaults

    init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.directory = directory ?? Self.defaultDirectory()
        self.defaults = defaults
    }

    func makeRecordingURL() throws -> URL {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("AED-Whisper-\(timestamp)-\(UUID().uuidString).wav")
    }

    var lastFailedRecordingURL: URL? {
        guard let path = defaults.string(forKey: Self.lastFailedPathKey), !path.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            defaults.removeObject(forKey: Self.lastFailedPathKey)
            return nil
        }
        return url
    }

    func markFailed(_ url: URL) {
        defaults.set(url.path, forKey: Self.lastFailedPathKey)
    }

    /// Keeps the take on disk so it can be transcribed again.
    ///
    /// Deleting on success made "run that one again" impossible in the case that
    /// actually matters: the transcript came back wrong rather than failing, and
    /// by the time the user noticed, the audio was gone. A bounded number of
    /// recent takes is retained instead; `pruneRecent` enforces the bound.
    func markSucceeded(_ url: URL) {
        if defaults.string(forKey: Self.lastFailedPathKey) == url.path {
            defaults.removeObject(forKey: Self.lastFailedPathKey)
        }
        pruneRecent()
    }

    /// Most recent take on disk, whether or not it failed.
    var lastRecordingURL: URL? {
        recordingsByNewestFirst().first
    }

    func discard(_ url: URL) {
        if defaults.string(forKey: Self.lastFailedPathKey) == url.path {
            defaults.removeObject(forKey: Self.lastFailedPathKey)
        }
        try? FileManager.default.removeItem(at: url)
    }

    func recordingsByNewestFirst() -> [URL] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return contents
            .filter { $0.pathExtension == "wav" }
            .sorted { first, second in
                let a = (try? first.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let b = (try? second.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return a > b
            }
    }

    /// Hard bound on retained audio: only the newest `keepLast` takes survive,
    /// regardless of age. Voice recordings should not pile up on disk.
    func pruneRecent(keepLast: Int = 10) {
        let recordings = recordingsByNewestFirst()
        guard recordings.count > keepLast else { return }
        // Compare resolved paths: the directory listing yields /private/var/…
        // while a stored path may be the /var/… symlink, and a plain string
        // comparison silently fails to protect the take it was meant to keep.
        let failedPath = defaults.string(forKey: Self.lastFailedPathKey)
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        for url in recordings.dropFirst(keepLast)
        where url.resolvingSymlinksInPath().path != failedPath {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func defaultDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent("AED Whisper", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    /// Remove old failed recordings to prevent unbounded disk usage.
    func pruneOldRecordings(keepLast: Int = 5, maxAgeDays: Int = 7) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-Double(maxAgeDays) * 86400)
        let wavFiles = contents
            .filter { $0.pathExtension == "wav" }
            .sorted { url1, url2 in
                let d1 = (try? url1.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                let d2 = (try? url2.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                return d1 > d2
            }

        for (index, file) in wavFiles.enumerated() {
            if index < keepLast { continue }
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created < cutoff {
                try? fm.removeItem(at: file)
            }
        }
    }
}
