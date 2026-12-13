import Foundation

struct MeetingSession: Codable, Equatable {
    let id: String
    let startedAt: Date
    var endedAt: Date?
}

struct MeetingChunk: Codable, Equatable {
    let index: Int
    let fileName: String
    let startedAt: Date
    let endedAt: Date

    /// The system-audio lane's file for this chunk (relative to the meeting
    /// directory, e.g. `audio/0007-system.wav`), if that lane was captured.
    /// `fileName` above always names the mic lane, which is recorded
    /// unconditionally; this field is the *optional* second lane, present
    /// only when `SystemAudioTap.probe()` reported `.available` when the
    /// meeting started and the tap actually produced audio for this chunk.
    ///
    /// A single `MeetingChunk` deliberately carries only one `startedAt` /
    /// `endedAt` pair for both lanes, rather than a separate pair per lane:
    /// that is what guarantees the two lanes share a clock. There is no
    /// second timestamp to drift out of sync with the first - both lanes of
    /// one chunk are, by construction, the same wall-clock window.
    ///
    /// Optional rather than required, and a plain field rather than a
    /// generic "lanes" array, because there are only ever exactly two
    /// possible lanes and the mic one already has a dedicated required
    /// field - an array would only ever hold zero or one extra entries for
    /// no benefit. This also keeps decoding of manifests written before
    /// dual-lane capture existed trivial: Swift's synthesized `Decodable`
    /// treats a missing key on an `Optional` stored property as `nil`
    /// rather than an error, so an old manifest with no `systemFileName`
    /// key at all still decodes cleanly and reports mic-only.
    var systemFileName: String? = nil
}

extension MeetingChunk {
    /// True for a chunk `MeetingStore.beginChunk` registered the moment its
    /// file opened, before there was any audio in it to describe -
    /// `endedAt` is set equal to `startedAt` at that point (see
    /// `beginChunk`'s own doc comment) and only becomes a real, later
    /// timestamp once `appendChunk` finalizes the same entry when the chunk
    /// actually closes. A meeting killed between those two moments -
    /// measured 4 September 2026, the same crash `MeetingRecovery.swift`
    /// exists to answer - leaves exactly this shape behind: an entry that
    /// is there, but whose audio was never finalized. Two genuinely
    /// distinct `Date()` calls are never bit-identical in practice, so this
    /// equality is a safe, deterministic marker rather than a heuristic.
    var isOpenPlaceholder: Bool { endedAt == startedAt }
}

struct MeetingTranscript: Codable, Equatable {
    let chunkIndex: Int
    let startedAt: Date
    let endedAt: Date
    let text: String
}

struct MeetingManifest: Codable, Equatable {
    var session: MeetingSession
    let sampleRate: Double
    let channels: Int
    var chunks: [MeetingChunk]
}

struct MeetingSegmentReadReport: Equatable {
    let segments: [MeetingSegment]
    /// Raw lines that did not decode. They are retained byte-for-byte so a
    /// later retry cannot silently destroy evidence from a torn write.
    let corruptLines: [Data]
    let readError: String?
    let fileExists: Bool

    var isCorrupt: Bool { readError != nil || !corruptLines.isEmpty }
}

private struct MeetingSegmentSourceIdentity: Hashable {
    let meetingID: String
    let lane: String
    let chunkIndex: Int
    let startMs: Int
    let endMs: Int

    init(_ segment: MeetingSegment) {
        meetingID = segment.meetingID
        lane = segment.lane.rawValue
        chunkIndex = segment.chunkIndex
        startMs = segment.startMs
        endMs = segment.endMs
    }
}

enum MeetingStoreError: Error, Equatable, LocalizedError {
    case segmentReadFailed(meetingID: String, reason: String)
    case segmentWriteReadBackFailed(meetingID: String, reason: String)
    case ambiguousSegmentMerge(meetingID: String, segmentID: String)

    var errorDescription: String? {
        switch self {
        case let .segmentReadFailed(meetingID, reason):
            return "could not read segments for \(meetingID): \(reason)"
        case let .segmentWriteReadBackFailed(meetingID, reason):
            return "segment write verification failed for \(meetingID): \(reason)"
        case let .ambiguousSegmentMerge(meetingID, segmentID):
            return "ambiguous human-field merge for \(segmentID) in \(meetingID)"
        }
    }
}

final class MeetingStore {
    let rootDirectory: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(rootDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.rootDirectory = rootDirectory ?? Self.defaultRootDirectory(fileManager: fileManager)
        self.fileManager = fileManager
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    func startSession(now: Date = Date()) throws -> MeetingSession {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let session = MeetingSession(id: "meeting-\(formatter.string(from: now))", startedAt: now, endedAt: nil)
        try fileManager.createDirectory(at: directory(for: session), withIntermediateDirectories: true)
        try writeManifest(MeetingManifest(session: session, sampleRate: 16_000, channels: 1, chunks: []))
        return session
    }

    func makeChunkURL(session: MeetingSession, index: Int) throws -> URL {
        let directory = directory(for: session).appendingPathComponent("audio", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(String(format: "%04d.wav", index + 1))
    }

    /// The system-audio lane's counterpart to `makeChunkURL` for the same
    /// chunk index, in the same `audio/` directory, so the pairing between
    /// the two lanes is obvious on disk: `0007.wav` (mic) sits next to
    /// `0007-system.wav` (system) - same index, same directory, distinct
    /// name.
    func makeSystemChunkURL(session: MeetingSession, index: Int) throws -> URL {
        let directory = directory(for: session).appendingPathComponent("audio", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(String(format: "%04d-system.wav", index + 1))
    }

    /// Every recorded chunk of a session, in order, for the passes that need the
    /// whole meeting rather than one chunk at a time.
    func chunkURLs(session: MeetingSession) -> [URL] {
        guard let manifest = try? readManifest(session: session) else { return [] }
        let root = directory(for: session)
        return manifest.chunks
            .sorted { $0.index < $1.index }
            .map { root.appendingPathComponent($0.fileName) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func nextChunkIndex(session: MeetingSession) -> Int {
        (try? readManifest(session: session).chunks.count) ?? 0
    }

    /// Every recorded chunk of a session, in manifest order, with each
    /// lane's file name and the chunk's own `startedAt`/`endedAt` - the per-
    /// chunk clock the two lanes share. Unlike `chunkURLs`, this is not
    /// filtered down to the mic file alone and does not require the file to
    /// exist on disk: callers that need both lanes' timing (segment
    /// emission) read the manifest through this rather than reaching past
    /// the store into `readManifest` themselves.
    func chunks(session: MeetingSession) -> [MeetingChunk] {
        guard let manifest = try? readManifest(session: session) else { return [] }
        return manifest.chunks.sorted { $0.index < $1.index }
    }

    /// Registers a chunk's mic file in the manifest the moment it OPENS -
    /// before a single frame of audio is necessarily on disk yet, and long
    /// before `appendChunk` below ever finalizes it. Measured 4 September
    /// 2026: the app was killed while two meetings on this machine were
    /// recording their very first chunk, so nothing had ever been written
    /// to `manifest.json` at all - `"chunks": []` - even though real,
    /// unfinalized audio sat in `audio/` the whole time
    /// (`MeetingRecovery.swift` recovers exactly that). Calling this the
    /// instant `AVAudioRecorder.record()` succeeds means a future crash in
    /// the same place leaves the chunk on record from the start, rather
    /// than leaving the manifest with nothing until a clean close.
    ///
    /// `endedAt` is set equal to `startedAt`: a zero-width placeholder
    /// `MeetingChunk.isOpenPlaceholder` recognises, and that `appendChunk`
    /// replaces in place - never duplicates - the moment this same chunk
    /// actually closes.
    @discardableResult
    func beginChunk(session: MeetingSession, fileURL: URL, startedAt: Date) throws -> MeetingChunk {
        var manifest = try readManifest(session: session)
        let chunk = MeetingChunk(
            index: manifest.chunks.count,
            fileName: "audio/\(fileURL.lastPathComponent)",
            startedAt: startedAt,
            endedAt: startedAt
        )
        manifest.chunks.append(chunk)
        try writeManifest(manifest)
        return chunk
    }

    /// Removes the manifest's placeholder for a chunk that opened
    /// (`beginChunk` above) but turned out to hold no audio.
    /// `MeetingRecorder.finishChunk()`'s existing discard path deletes the
    /// file itself in exactly this case; without this the manifest would
    /// go on citing a chunk whose file no longer exists on disk. A no-op
    /// when the last chunk is not this file's still-open placeholder -
    /// nothing to discard, e.g. a meeting recorded before `beginChunk`
    /// existed, or a caller that never registered one.
    func discardOpenChunk(session: MeetingSession, fileURL: URL) throws {
        var manifest = try readManifest(session: session)
        let fileName = "audio/\(fileURL.lastPathComponent)"
        guard let last = manifest.chunks.last, last.fileName == fileName, last.isOpenPlaceholder else { return }
        manifest.chunks.removeLast()
        try writeManifest(manifest)
    }

    /// Records one chunk in the manifest. `systemFileURL` is the system-audio
    /// lane's file for the same chunk, when that lane was captured; leaving
    /// it `nil` (the default) records the chunk as mic-only, which is
    /// exactly what happens today and what every existing caller still gets
    /// unless it opts in to the second lane.
    ///
    /// `beginChunk` above may already have reserved this exact index as an
    /// open placeholder for the same file - if the manifest's last chunk
    /// is that placeholder (matched on file name, not just index, so this
    /// can never confuse an unrelated chunk for the one actually
    /// finishing), this finalizes that same entry in place rather than
    /// appending a second one for audio already on record. Every existing
    /// caller that never calls `beginChunk` first still appends a brand
    /// new entry exactly as before.
    @discardableResult
    func appendChunk(
        session: MeetingSession,
        fileURL: URL,
        startedAt: Date,
        endedAt: Date,
        systemFileURL: URL? = nil
    ) throws -> MeetingChunk {
        var manifest = try readManifest(session: session)
        let fileName = "audio/\(fileURL.lastPathComponent)"
        let systemFileName = systemFileURL.map { "audio/\($0.lastPathComponent)" }

        if let last = manifest.chunks.last, last.fileName == fileName, last.isOpenPlaceholder {
            let chunk = MeetingChunk(
                index: last.index,
                fileName: fileName,
                startedAt: last.startedAt,
                endedAt: endedAt,
                systemFileName: systemFileName
            )
            manifest.chunks[manifest.chunks.count - 1] = chunk
            try writeManifest(manifest)
            return chunk
        }

        let chunk = MeetingChunk(
            index: manifest.chunks.count,
            fileName: fileName,
            startedAt: startedAt,
            endedAt: endedAt,
            systemFileName: systemFileName
        )
        manifest.chunks.append(chunk)
        try writeManifest(manifest)
        return chunk
    }

    func appendTranscript(_ transcript: MeetingTranscript, session: MeetingSession) throws {
        let url = directory(for: session).appendingPathComponent("transcript.jsonl")
        var transcripts = self.transcripts(session: session)
        if let index = transcripts.firstIndex(where: { $0.chunkIndex == transcript.chunkIndex }) {
            transcripts[index] = transcript
        } else {
            transcripts.append(transcript)
        }
        transcripts.sort { $0.chunkIndex < $1.chunkIndex }
        var data = Data()
        for item in transcripts {
            data.append(try encoder.encode(item))
            data.append(0x0A)
        }
        try data.write(to: url, options: .atomic)
    }

    func transcripts(session: MeetingSession) -> [MeetingTranscript] {
        let url = directory(for: session).appendingPathComponent("transcript.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? decoder.decode(MeetingTranscript.self, from: Data($0.utf8)) }
    }

    func finish(session: MeetingSession, now: Date = Date()) throws -> MeetingSession {
        var manifest = try readManifest(session: session)
        manifest.session.endedAt = now
        try writeManifest(manifest)
        return manifest.session
    }

    func writeSummary(_ text: String, session: MeetingSession) throws -> URL {
        let url = directory(for: session).appendingPathComponent("summary.md")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Merges segment-level transcript records into `segments.jsonl`.
    /// Repeating a batch replaces the same ids instead of appending duplicates;
    /// the file is rewritten atomically and read back before this returns.
    func writeSegments(_ segments: [MeetingSegment], for meetingID: String) throws {
        guard !segments.isEmpty else { return }
        let report = readSegmentsReport(for: meetingID)
        try throwIfUnreadable(report, meetingID: meetingID)
        let merged = try mergeSegments(
            incoming: report.segments + segments,
            existing: report.segments,
            preserveUnmatchedHumanSegments: false
        )
        try writeCompleteSegments(merged, corruptLines: report.corruptLines, for: meetingID)
    }

    /// Replaces the generated segment set as one atomic operation. Existing
    /// human fields survive by exact source identity; edited/profile-linked
    /// old segments whose ids are no longer generated are retained rather than destroyed.
    func replaceSegments(_ segments: [MeetingSegment], for meetingID: String) throws {
        let report = readSegmentsReport(for: meetingID)
        try throwIfUnreadable(report, meetingID: meetingID)
        let merged = try mergeSegments(
            incoming: segments,
            existing: report.segments,
            preserveUnmatchedHumanSegments: true
        )
        try writeCompleteSegments(merged, corruptLines: report.corruptLines, for: meetingID)
    }

    /// Compatibility read: callers that only need valid segments keep the old
    /// behavior. Use `readSegmentsReport` when completeness matters.
    func readSegments(for meetingID: String) -> [MeetingSegment] {
        let report = readSegmentsReport(for: meetingID)
        if let readError = report.readError {
            DebugLogger.shared.log(
                "meeting \(meetingID): segment read failed: \(readError)",
                source: "MeetingStore"
            )
        }
        if !report.corruptLines.isEmpty {
            DebugLogger.shared.log(
                "meeting \(meetingID): \(report.corruptLines.count) unreadable segment line(s) skipped",
                source: "MeetingStore"
            )
        }
        return report.segments
    }

    /// Full read status for lifecycle code. Missing files are an empty,
    /// readable history; malformed lines and I/O failures are explicit.
    func readSegmentsReport(for meetingID: String) -> MeetingSegmentReadReport {
        let url = segmentsURL(for: meetingID)
        guard fileManager.fileExists(atPath: url.path) else {
            return MeetingSegmentReadReport(segments: [], corruptLines: [], readError: nil, fileExists: false)
        }
        do {
            let data = try Data(contentsOf: url)
            var segments: [MeetingSegment] = []
            var corruptLines: [Data] = []
            for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                let raw = Data(line)
                if let segment = try? decoder.decode(MeetingSegment.self, from: raw) {
                    segments.append(segment)
                } else {
                    corruptLines.append(raw)
                }
            }
            return MeetingSegmentReadReport(
                segments: segments,
                corruptLines: corruptLines,
                readError: nil,
                fileExists: true
            )
        } catch {
            return MeetingSegmentReadReport(
                segments: [],
                corruptLines: [],
                readError: error.localizedDescription,
                fileExists: true
            )
        }
    }

    /// The session record for a meeting, read straight off its manifest, for
    /// callers that only have the meeting's id (a stored segment, an old
    /// summary on disk) and need the meeting's `startedAt` to make sense of
    /// it - `nil` if there is no manifest to read, which a real meeting
    /// directory always has.
    func session(forMeetingID meetingID: String) -> MeetingSession? {
        try? readManifest(meetingID: meetingID).session
    }

    /// Every stored segment for a meeting, sorted by `startMs` - the timeline
    /// a meeting is actually read back in, regardless of which lane or what
    /// order the two lanes were written in. This is the read side of
    /// `writeSegments`: together they make the segment file on disk the
    /// thing everything downstream reads, rather than a by-product nothing
    /// looks at again.
    func transcript(for meetingID: String) -> [MeetingSegment] {
        readSegments(for: meetingID).sorted { $0.startMs < $1.startMs }
    }

    /// Attaches a speaker in one meeting to a person, or detaches them.
    ///
    /// The segment stores the profile's **id**, never their name. A display
    /// name is content: storing it here would mean that correcting someone's
    /// name later rewrites every segment of every meeting they ever appeared
    /// in, and that two different people called Alex become one person. The
    /// name lives once, on the profile in `SpeakerDirectory`.
    ///
    /// Passing nil detaches, which is how a speaker goes back to Unknown.
    /// `speakerID` itself is never rewritten - it is the diarizer's own record
    /// of which turns were one voice, and it has to stay comparable to what the
    /// diarizer produced.
    @discardableResult
    func assignSpeaker(_ speakerID: String, toProfile profileID: String?, meetingID: String) throws -> Int {
        let segments = readSegments(for: meetingID)
        guard !segments.isEmpty else { return 0 }

        var updated = 0
        let rewritten = segments.map { segment -> MeetingSegment in
            guard segment.speakerID == speakerID else { return segment }
            updated += 1
            var copy = segment
            copy.profileID = profileID
            return copy
        }
        guard updated > 0 else { return 0 }
        try overwriteSegments(rewritten, for: meetingID)
        return updated
    }

    func directory(for session: MeetingSession) -> URL {
        directory(forMeetingID: session.id)
    }

    func directory(forMeetingID meetingID: String) -> URL {
        rootDirectory.appendingPathComponent(meetingID, isDirectory: true)
    }

    // MARK: - Voice prints, per meeting

    /// The voice print heard for each `Speaker N` in one meeting.
    ///
    /// Kept beside the segments rather than on them: an embedding is a few
    /// hundred floats, and a meeting has hundreds of segments, so putting it on
    /// the record would multiply the transcript's size by the length of a
    /// vector for no reason. It is per speaker, so it is stored per speaker.
    ///
    /// Without this the after-meeting review has nothing to compare against and
    /// can never suggest who a voice might be - which is what it did until now.
    func writeVoicePrints(_ prints: [String: [Float]], for meetingID: String) throws {
        guard !prints.isEmpty else { return }
        let dir = directory(forMeetingID: meetingID)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try encoder.encode(prints)
        try data.write(to: voicePrintsURL(for: meetingID), options: .atomic)
    }

    /// Empty for a meeting recorded before voice prints were kept, which is not
    /// an error - the review simply offers no suggestions for it.
    func voicePrints(for meetingID: String) -> [String: [Float]] {
        guard let data = try? Data(contentsOf: voicePrintsURL(for: meetingID)),
              let prints = try? decoder.decode([String: [Float]].self, from: data)
        else {
            return [:]
        }
        return prints
    }

    /// The most recent meeting on disk, newest first, or nil when there are
    /// none. Meeting ids are timestamped, so sorting them sorts by time.
    func latestMeetingID() -> String? {
        let contents = (try? fileManager.contentsOfDirectory(atPath: rootDirectory.path)) ?? []
        // Directories only. A meeting is a folder, and anything else that lands
        // in here - a stray database, a .DS_Store, an export someone dropped -
        // was being counted as a meeting with no chunks and no transcript.
        return contents
            .filter { name in
                guard !name.hasPrefix(".") else { return false }
                var isDirectory: ObjCBool = false
                let path = rootDirectory.appendingPathComponent(name, isDirectory: true).path
                guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else { return false }
                return isDirectory.boolValue
            }
            .sorted()
            .last
    }

    /// Every meeting on disk, newest first. Meeting ids are timestamped
    /// (`startSession`'s `"yyyy-MM-dd-HHmmss"` format), so sorting them
    /// lexicographically sorts them by time - the same fact `latestMeetingID`
    /// already leans on, this just does not stop at the first one. Read-only:
    /// nothing here is ever written back.
    func allMeetingIDs() -> [String] {
        let contents = (try? fileManager.contentsOfDirectory(atPath: rootDirectory.path)) ?? []
        return contents
            .filter { !$0.hasPrefix(".") }
            .sorted(by: >)
    }

    /// The on-disk modification time of a meeting's `segments.jsonl`, or nil
    /// when it does not exist yet (a meeting with no segments, or none
    /// recorded at all). Read-only, added for `MeetingSearch`: it needs to
    /// know whether a meeting's stored segments changed since they were last
    /// read - a human edit, more chunks transcribed - without paying the
    /// cost of re-reading and re-parsing every line just to find out. A stat
    /// call is cheap; `readSegments` is not, on a long meeting.
    func segmentsModifiedAt(forMeetingID meetingID: String) -> Date? {
        let attributes = try? fileManager.attributesOfItem(atPath: segmentsURL(for: meetingID).path)
        return attributes?[.modificationDate] as? Date
    }

    private func voicePrintsURL(for meetingID: String) -> URL {
        directory(forMeetingID: meetingID).appendingPathComponent("voice-prints.json")
    }

    private func segmentsURL(for meetingID: String) -> URL {
        directory(forMeetingID: meetingID).appendingPathComponent("segments.jsonl")
    }

    /// Rewrites `segments.jsonl` in place, replacing its entire contents.
    /// Unlike `writeSegments` (append-only, safe to call repeatedly as
    /// chunks finish), this is for cases where existing lines must actually
    /// change: a speaker rename touching every one of that speaker's
    /// segments at once, or a human transcript edit (`MeetingEdit.swift`).
    /// Internal rather than private so the editing operations, which live in
    /// their own file to keep this one focused on capture, can reuse the
    /// same atomic-write path instead of duplicating it.
    func overwriteSegments(_ segments: [MeetingSegment], for meetingID: String) throws {
        let report = readSegmentsReport(for: meetingID)
        try throwIfUnreadable(report, meetingID: meetingID)
        let merged = try mergeSegments(
            incoming: segments,
            existing: [],
            preserveUnmatchedHumanSegments: false
        )
        try writeCompleteSegments(merged, corruptLines: report.corruptLines, for: meetingID)
    }

    private func throwIfUnreadable(_ report: MeetingSegmentReadReport, meetingID: String) throws {
        if let readError = report.readError {
            throw MeetingStoreError.segmentReadFailed(meetingID: meetingID, reason: readError)
        }
    }

    private func mergeSegments(
        incoming: [MeetingSegment],
        existing: [MeetingSegment],
        preserveUnmatchedHumanSegments: Bool
    ) throws -> [MeetingSegment] {
        var result: [MeetingSegment] = []
        var indexByID: [String: Int] = [:]
        var matchedExisting = Set<Int>()

        func hasHumanFields(_ segment: MeetingSegment) -> Bool {
            segment.profileID != nil || segment.textEdited != nil
        }

        var existingIndicesByID: [String: [Int]] = [:]
        var existingIndicesBySource: [MeetingSegmentSourceIdentity: [Int]] = [:]
        for index in existing.indices {
            existingIndicesByID[existing[index].segmentID, default: []].append(index)
            existingIndicesBySource[MeetingSegmentSourceIdentity(existing[index]), default: []].append(index)
        }

        func add(_ segment: MeetingSegment, preserving existingSegment: MeetingSegment? = nil) {
            var merged = segment
            if let existingSegment {
                merged.profileID = existingSegment.profileID ?? merged.profileID
                merged.textEdited = existingSegment.textEdited ?? merged.textEdited
            }
            if let index = indexByID[merged.segmentID] {
                result[index] = merged
            } else {
                indexByID[merged.segmentID] = result.count
                result.append(merged)
            }
        }

        for segment in incoming {
            let idCandidates = existingIndicesByID[segment.segmentID] ?? []
            let sourceCandidates = existingIndicesBySource[MeetingSegmentSourceIdentity(segment)] ?? []
            let humanIDCandidates = idCandidates.filter { hasHumanFields(existing[$0]) }
            let humanSourceCandidates = sourceCandidates.filter { hasHumanFields(existing[$0]) }

            if idCandidates.count > 1 && !humanIDCandidates.isEmpty {
                throw MeetingStoreError.ambiguousSegmentMerge(meetingID: segment.meetingID, segmentID: segment.segmentID)
            }
            if sourceCandidates.count > 1 && !humanSourceCandidates.isEmpty {
                throw MeetingStoreError.ambiguousSegmentMerge(meetingID: segment.meetingID, segmentID: segment.segmentID)
            }

            let idCandidate = idCandidates.first
            let sourceCandidate = sourceCandidates.first
            if let idCandidate, let sourceCandidate, idCandidate != sourceCandidate {
                if hasHumanFields(existing[idCandidate]) {
                    throw MeetingStoreError.ambiguousSegmentMerge(meetingID: segment.meetingID, segmentID: segment.segmentID)
                }
                matchedExisting.insert(sourceCandidate)
                add(segment, preserving: existing[sourceCandidate])
                continue
            }

            if let sourceCandidate {
                matchedExisting.insert(sourceCandidate)
                add(segment, preserving: existing[sourceCandidate])
            } else if let idCandidate {
                if MeetingSegmentSourceIdentity(existing[idCandidate]) == MeetingSegmentSourceIdentity(segment) {
                    matchedExisting.insert(idCandidate)
                    add(segment, preserving: existing[idCandidate])
                } else {
                    if hasHumanFields(existing[idCandidate]) {
                        throw MeetingStoreError.ambiguousSegmentMerge(meetingID: segment.meetingID, segmentID: segment.segmentID)
                    }
                    add(segment)
                }
            } else {
                add(segment)
            }
        }

        if preserveUnmatchedHumanSegments {
            for index in existing.indices where
                !matchedExisting.contains(index) && hasHumanFields(existing[index])
            {
                add(existing[index])
            }
        }
        return result
    }

    private func writeCompleteSegments(
        _ segments: [MeetingSegment],
        corruptLines: [Data],
        for meetingID: String
    ) throws {
        let dir = directory(forMeetingID: meetingID)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        var data = Data()
        for segment in segments {
            data.append(try encoder.encode(segment))
            data.append(0x0A)
        }
        for line in corruptLines {
            data.append(line)
            if line.last != 0x0A { data.append(0x0A) }
        }
        try data.write(to: segmentsURL(for: meetingID), options: .atomic)

        let report = readSegmentsReport(for: meetingID)
        guard report.readError == nil,
              report.segments == segments,
              report.corruptLines == corruptLines
        else {
            throw MeetingStoreError.segmentWriteReadBackFailed(
                meetingID: meetingID,
                reason: report.readError ?? "stored ids or corrupt-line evidence did not match"
            )
        }
    }

    private func readManifest(session: MeetingSession) throws -> MeetingManifest {
        try readManifest(meetingID: session.id)
    }

    private func readManifest(meetingID: String) throws -> MeetingManifest {
        try decoder.decode(MeetingManifest.self, from: Data(contentsOf: manifestURL(forMeetingID: meetingID)))
    }

    private func writeManifest(_ manifest: MeetingManifest) throws {
        try encoder.encode(manifest).write(to: manifestURL(for: manifest.session), options: .atomic)
    }

    private func manifestURL(for session: MeetingSession) -> URL {
        manifestURL(forMeetingID: session.id)
    }

    private func manifestURL(forMeetingID meetingID: String) -> URL {
        directory(forMeetingID: meetingID).appendingPathComponent("manifest.json")
    }

    private static func defaultRootDirectory(fileManager: FileManager) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AED Whisper/Meetings", isDirectory: true)
    }
}
