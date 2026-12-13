import Foundation

/// Recovers audio `MeetingRecorder.finishChunk()` never got to hand to the
/// manifest.
///
/// Measured 4 September 2026: 12 of 28 meetings on this machine held no
/// segments at all. Two of them
/// (`meeting-2026-09-04-141718`, `meeting-2026-09-04-152750`) held
/// `audio/0001.wav` and `audio/0001-system.wav` on disk while
/// `manifest.json` said `"chunks": []`. The app was killed while each was
/// recording its very first chunk, so `finishChunk()` never ran - nothing
/// is written to the manifest until a chunk closes (see
/// `MeetingStore.appendChunk`), and `AVAudioRecorder`/`AVAudioFile` both
/// leave their WAV header unfinalised until then too, so the files read as
/// 0.000000 seconds. Everything anyone said into either lane was on disk
/// and unreachable.
///
/// Pure and testable on purpose: everything here is file I/O against a
/// `MeetingStore`, with no UI and no transcription. The launch-time caller
/// (`AppDelegate`) is what hands a recovered chunk on to
/// `MeetingCoordinator`'s own finalize pass afterwards - see
/// `MeetingCoordinator.finalizeRecovered(session:chunks:)`.
enum MeetingRecovery {

    /// One meeting whose `audio/` directory holds real, playable audio the
    /// manifest does not (yet) know about, grouped by the chunk index
    /// encoded in each file's name (`NNNN.wav` / `NNNN-system.wav`) so the
    /// two lanes of one crashed chunk are recovered together rather than as
    /// two unrelated files.
    struct OrphanedMeeting {
        let session: MeetingSession
        let chunks: [OrphanedChunk]
    }

    /// One chunk index's worth of orphaned audio. Either file may be nil -
    /// a meeting with no system lane never had one to begin with, and a
    /// lane whose own file is too small to hold anything (see
    /// `orphans(in:)`) simply never appears here.
    struct OrphanedChunk {
        let index: Int
        let micURL: URL?
        let systemURL: URL?
    }

    /// Every meeting under `store` whose `audio/` directory holds a file
    /// that is:
    ///
    /// 1. Not already accounted for by a *closed* manifest chunk -
    ///    `MeetingChunk.isOpenPlaceholder` chunks do not count.
    ///    `MeetingRecorder.beginChunk` (added alongside this file) registers
    ///    a placeholder the moment a chunk opens, before its audio is real;
    ///    a kill between that registration and the close that would have
    ///    replaced it leaves exactly that shape on disk, and it needs the
    ///    same recovery as a chunk the manifest never mentioned at all.
    /// 2. Bigger than that lane's own WAV header
    ///    (`MeetingRecorder.waveHeaderBytes` for the mic lane,
    ///    `.systemWaveHeaderBytes` for the system lane) - a cheap gate, not
    ///    the real proof: a file that is only ever its own header, no
    ///    matter how it is repaired, holds no audio to recover, and
    ///    `recover(_:store:)`'s own call to `PartialWaveFile.repaired`
    ///    refuses exactly that file for real (a zero-length payload).
    ///
    /// A meeting whose `audio/` directory cannot be listed at all (missing,
    /// unreadable) is skipped rather than reported empty-handed - nothing
    /// to recover is not the same claim as "every file is accounted for".
    static func orphans(in store: MeetingStore) -> [OrphanedMeeting] {
        store.allMeetingIDs().compactMap { orphanedMeeting(forMeetingID: $0, store: store) }
    }

    /// Meetings whose chunks are all on record and whose audio is all
    /// accounted for, and which still have no transcript.
    ///
    /// Measured 5 September, and it is the larger half of the loss: of the
    /// 12 meetings with no `segments.jsonl`, only two had audio missing from
    /// the manifest. The other ten had every chunk registered - 67 of them
    /// in one case, 76 in another - and simply never reached the final
    /// transcription pass, because the app was closed before `stop()` ran
    /// and nothing ever tries again. 73 minutes of recorded speech sat on
    /// disk, indexed, and unread. A meeting that was recorded and never
    /// transcribed is finished on the next launch instead.
    /// Written after one recovery attempt, whatever its outcome. Delete the
    /// file to let a meeting be tried again.
    static func attemptMarker(for session: MeetingSession, store: MeetingStore) -> URL {
        store.directory(for: session).appendingPathComponent("recovery-attempted")
    }

    static func markAttempted(_ session: MeetingSession, store: MeetingStore) {
        try? Data().write(to: attemptMarker(for: session, store: store))
    }

    static func unfinished(in store: MeetingStore) -> [(session: MeetingSession, chunks: [MeetingChunk])] {
        store.allMeetingIDs().compactMap { meetingID in
            guard let session = store.session(forMeetingID: meetingID) else { return nil }
            let chunks = store.chunks(session: session).filter { !$0.isOpenPlaceholder }
            guard !chunks.isEmpty else { return nil }
            let transcript = store.directory(for: session).appendingPathComponent("segments.jsonl")
            let size = (try? transcript.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size == 0 else { return nil }
            // Once. A meeting whose chunks are silent or empty of speech can
            // never finish, and retrying it on every launch held the app in
            // "summarising" with a spinner for five minutes at a time
            // (7 September, the owner: "why did it take so long to start").
            guard !FileManager.default.fileExists(atPath: attemptMarker(for: session, store: store).path) else { return nil }
            return (session, chunks)
        }
    }

    private static func orphanedMeeting(forMeetingID meetingID: String, store: MeetingStore) -> OrphanedMeeting? {
        guard let session = store.session(forMeetingID: meetingID) else { return nil }

        // A chunk still open (see this method's own doc comment, point 1)
        // does not remove its mic file from consideration - only a chunk
        // that actually closed does. `systemFileName` is only ever set at
        // close time (`beginChunk` never sets it), so it needs no such
        // exception.
        var accountedFor = Set<String>()
        for chunk in store.chunks(session: session) {
            if !chunk.isOpenPlaceholder { accountedFor.insert(chunk.fileName) }
            if let systemFileName = chunk.systemFileName { accountedFor.insert(systemFileName) }
        }

        let audioDirectory = store.directory(forMeetingID: meetingID).appendingPathComponent("audio", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: audioDirectory, includingPropertiesForKeys: [.fileSizeKey]
        ) else { return nil }

        var byIndex: [Int: (mic: URL?, system: URL?)] = [:]
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasSuffix(".wav"), !accountedFor.contains("audio/\(name)") else { continue }
            guard let index = chunkIndex(fromFileName: name) else { continue }

            let isSystemLane = name.hasSuffix("-system.wav")
            let headerBytes = isSystemLane ? MeetingRecorder.systemWaveHeaderBytes : MeetingRecorder.waveHeaderBytes
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > headerBytes else {
                continue
            }

            var entry = byIndex[index] ?? (mic: nil, system: nil)
            if isSystemLane { entry.system = url } else { entry.mic = url }
            byIndex[index] = entry
        }

        guard !byIndex.isEmpty else { return nil }
        let chunks = byIndex.map { OrphanedChunk(index: $0.key, micURL: $0.value.mic, systemURL: $0.value.system) }
        return OrphanedMeeting(session: session, chunks: chunks)
    }

    /// Parses the zero-padded chunk index out of `"0001.wav"` /
    /// `"0001-system.wav"` - the exact inverse of
    /// `MeetingStore.makeChunkURL`/`makeSystemChunkURL`'s own
    /// `String(format: "%04d...", index + 1)`. A name this store did not
    /// itself produce (a stray file dropped into `audio/` by hand) simply
    /// fails to parse and is ignored rather than guessed at.
    private static func chunkIndex(fromFileName name: String) -> Int? {
        let digits = name.prefix { $0.isNumber }
        guard !digits.isEmpty, let oneBased = Int(digits) else { return nil }
        return oneBased - 1
    }

    /// Repairs and re-registers every chunk `orphans(in:)` found for one
    /// meeting, in index order, and returns the chunks `store` now has for
    /// them - `[]` if none of the candidates actually had a repairable
    /// payload.
    ///
    /// The mic file takes the chunk's required `fileName` slot when it
    /// repairs; if it does not (missing, or only ever its own header - see
    /// `orphans(in:)`), a repairable system file takes that slot instead
    /// rather than being discarded. That is the one place this diverges
    /// from `MeetingRecorder.finishChunk()`'s live discard, which drops a
    /// chunk's system audio right along with an empty mic file - the right
    /// call there, because a meeting still recording has a next chunk to
    /// fall back on; a meeting already crashed has no next chunk, so
    /// keeping real, recovered audio in whichever lane actually has it is
    /// strictly better than losing it. `MeetingChunk.fileName` has no
    /// "which lane" requirement beyond needing *a* file, and the person on
    /// the system lane's audio said something too.
    @discardableResult
    static func recover(_ orphan: OrphanedMeeting, store: MeetingStore) -> [MeetingChunk] {
        // A chunk `beginChunk` already registered (see `orphans(in:)`,
        // point 1) knows its own real `startedAt` - reuse it rather than
        // the cruder fallback below, which is all a chunk the manifest
        // never mentioned at all has to go on. Built with `reduce` rather
        // than `Dictionary(uniqueKeysWithValues:)`: a recovery tool must
        // never crash on a manifest already found to be in an unexpected
        // state, even a state that should not be reachable in practice
        // (two placeholders sharing a file name).
        let placeholderStartTimes = store.chunks(session: orphan.session)
            .filter(\.isOpenPlaceholder)
            .reduce(into: [String: Date]()) { dict, chunk in dict[chunk.fileName] = chunk.startedAt }

        var recovered: [MeetingChunk] = []
        var previousEndedAt = orphan.session.startedAt

        for candidate in orphan.chunks.sorted(by: { $0.index < $1.index }) {
            let repairedMic = candidate.micURL.flatMap(repairedInPlace)
            let repairedSystem = candidate.systemURL.flatMap(repairedInPlace)

            let primaryURL: URL
            let systemURL: URL?
            if let repairedMic {
                primaryURL = repairedMic
                systemURL = repairedSystem
            } else if let repairedSystem {
                primaryURL = repairedSystem
                systemURL = nil
            } else {
                continue
            }

            // Neither the true start nor the true end survived the crash -
            // the manifest never recorded either. `startedAt` falls back to
            // whichever reference point is closest to true: the chunk's own
            // placeholder start if `beginChunk` had already registered one,
            // otherwise the previous recovered chunk's end, otherwise the
            // session's own start for the first chunk of a meeting.
            // `endedAt` falls back to the recovered file's own last-modified
            // time - nothing writes to a chunk file after the process that
            // owned it dies, so that timestamp is the closest available
            // fact to "when recording actually stopped".
            let startedAt = placeholderStartTimes["audio/\(primaryURL.lastPathComponent)"] ?? previousEndedAt
            let endedAt = latestModificationDate(of: [primaryURL, systemURL].compactMap { $0 }) ?? startedAt

            guard let chunk = try? store.appendChunk(
                session: orphan.session,
                fileURL: primaryURL,
                startedAt: startedAt,
                endedAt: endedAt,
                systemFileURL: systemURL
            ) else {
                continue
            }
            recovered.append(chunk)
            previousEndedAt = endedAt
        }
        return recovered
    }

    /// Rewrites a chunk file's own stale header in place - the same repair
    /// `PartialWaveFile.repaired` already performs for the live preview
    /// (see that file's own doc comment) - and returns its URL once the
    /// bytes on disk are the repaired ones, or nil when there was nothing
    /// to repair: a file that is only its own header (`repaired` refuses a
    /// zero-length payload) or one this project does not recognise as a
    /// wave file at all.
    /// Repairs every chunk file of a meeting whose chunks are all on record
    /// but whose transcript never appeared.
    ///
    /// Measured 5 September: two such meetings were handed to the
    /// transcriber and produced nothing at all within five minutes each,
    /// because their WAV headers were left unfinalised by the same crash
    /// that stopped the transcript - the recogniser read 0.000000 seconds
    /// and had nothing to say. `orphans` repaired headers; this path did
    /// not, and it is the same disk and the same crash.
    @discardableResult
    static func repairChunks(of session: MeetingSession, store: MeetingStore) -> Int {
        let directory = store.directory(for: session)
        var repaired = 0
        for chunk in store.chunks(session: session) {
            for name in [chunk.fileName, chunk.systemFileName].compactMap({ $0 }) {
                if repairedInPlace(directory.appendingPathComponent(name)) != nil { repaired += 1 }
            }
        }
        return repaired
    }

    private static func repairedInPlace(_ url: URL) -> URL? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let repaired = PartialWaveFile.repaired(data)
        else {
            return nil
        }
        do {
            try repaired.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private static func latestModificationDate(of urls: [URL]) -> Date? {
        urls.compactMap { url in
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }.max()
    }
}
