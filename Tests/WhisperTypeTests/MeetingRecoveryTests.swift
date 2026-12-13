import XCTest
@testable import AEDWhisper

/// Exercises `MeetingRecovery` against exactly the shape the 4 September
/// 2026 crash left behind: a manifest with `"chunks": []` and a chunk file
/// on disk whose WAV header was never finalised. See `MeetingRecovery.swift`'s
/// own doc comment for the measured defect.
final class MeetingRecoveryTests: XCTestCase {

    // MARK: - Fixtures

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("meeting-recovery-\(UUID().uuidString)", isDirectory: true)
    }

    /// A chunk file shaped exactly like the two real crashed meetings: a
    /// real 16-byte PCM `fmt ` chunk (16 kHz mono 16-bit, this project's
    /// one recording format), a filler chunk padding the header out to
    /// `reservedHeader` bytes - mirroring the real files' own filler chunk
    /// - and a `data` chunk whose declared size is left at 0, the
    /// "never got to rewrite its own length" state `AVAudioRecorder` and
    /// `AVAudioFile` both leave an in-flight file in, while
    /// `realPayloadBytes` of actual audio already sit on disk after it.
    /// `realPayloadBytes: 0` is the other real shape this suite must
    /// refuse: a file that is only ever its own header.
    private func unfinalizedWave(realPayloadBytes: Int, reservedHeader: Int = MeetingRecorder.waveHeaderBytes) -> Data {
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(contentsOf: [0, 0, 0, 0]) // RIFF size - left stale on purpose
        data.append(contentsOf: Array("WAVE".utf8))

        data.append(contentsOf: Array("fmt ".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian, Array.init)) // fmt chunk size
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))  // PCM
        data.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian, Array.init))  // mono
        data.append(contentsOf: withUnsafeBytes(of: UInt32(16_000).littleEndian, Array.init)) // sample rate
        data.append(contentsOf: withUnsafeBytes(of: UInt32(32_000).littleEndian, Array.init)) // byte rate
        data.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian, Array.init))  // block align
        data.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian, Array.init)) // bits per sample

        // 12 (RIFF/size/WAVE) + 8 (fmt header) + 16 (fmt body) = 36 bytes so
        // far. A filler chunk pads the rest of the reserved header - 8 more
        // bytes for the "data" chunk's own header land exactly at
        // `reservedHeader`, matching the real files (see the implementation
        // report: `meeting-2026-09-04-152750/audio/0001-system.wav` walks
        // exactly this way - JUNK-ish filler, `fmt `, filler, `data` at 4088).
        let fillerBodySize = reservedHeader - 36 - 8 - 8
        precondition(fillerBodySize >= 0, "reservedHeader too small for this fixture")
        data.append(contentsOf: Array("FLLR".utf8))
        data.append(contentsOf: withUnsafeBytes(of: UInt32(fillerBodySize).littleEndian, Array.init))
        data.append(Data(repeating: 0, count: fillerBodySize))

        data.append(contentsOf: Array("data".utf8))
        data.append(contentsOf: [0, 0, 0, 0]) // data size - left stale on purpose
        data.append(Data(repeating: 1, count: realPayloadBytes))
        XCTAssertEqual(data.count, reservedHeader + realPayloadBytes, "fixture arithmetic")
        return data
    }

    /// 16 kHz mono 16-bit: `realPayloadBytes / 2` samples at 16000/s.
    private func expectedDuration(realPayloadBytes: Int) -> Double {
        Double(realPayloadBytes / 2) / 16_000.0
    }

    // MARK: - Tests

    /// The exact shape of the two real crashed meetings: manifest chunks
    /// empty, one mic file on disk whose header was never finalised but
    /// which holds real audio. `orphans` must find it, and `recover` must
    /// repair its duration to the real value and leave the manifest
    /// listing it.
    func testOrphansFindsAndRecoversAChunkTheManifestNeverSaw() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let audioDirectory = store.directory(for: session).appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        let micURL = audioDirectory.appendingPathComponent("0001.wav")
        try unfinalizedWave(realPayloadBytes: 1_000).write(to: micURL)

        let orphans = MeetingRecovery.orphans(in: store)
        XCTAssertEqual(orphans.count, 1)
        let orphan = try XCTUnwrap(orphans.first)
        XCTAssertEqual(orphan.session.id, session.id)
        XCTAssertEqual(orphan.chunks.count, 1)
        XCTAssertEqual(orphan.chunks.first?.index, 0)
        XCTAssertEqual(orphan.chunks.first?.micURL?.lastPathComponent, "0001.wav")
        XCTAssertNil(orphan.chunks.first?.systemURL)

        let recovered = MeetingRecovery.recover(orphan, store: store)
        XCTAssertEqual(recovered.count, 1)
        let chunk = try XCTUnwrap(recovered.first)
        XCTAssertEqual(chunk.fileName, "audio/0001.wav")
        XCTAssertNil(chunk.systemFileName)

        // The real proof: the repaired file actually decodes, and to the
        // true duration - not just that some bytes changed.
        let duration = MeetingAudio.duration(of: micURL)
        XCTAssertEqual(duration, expectedDuration(realPayloadBytes: 1_000), accuracy: 0.0001)

        // The manifest itself, re-read from disk, must now list it.
        XCTAssertEqual(store.chunks(session: session).map(\.fileName), ["audio/0001.wav"])
    }

    /// A file that is only ever its own header, no matter how large, holds
    /// no audio - repairing its length fields would still describe zero
    /// frames. It must never be reported as recoverable.
    func testMeetingWhoseAudioIsOnlyAHeaderIsNotRecovered() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let audioDirectory = store.directory(for: session).appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try unfinalizedWave(realPayloadBytes: 0).write(to: audioDirectory.appendingPathComponent("0001.wav"))

        XCTAssertTrue(MeetingRecovery.orphans(in: store).isEmpty)
        XCTAssertEqual(store.chunks(session: session), [])
    }

    /// A meeting recorded and finished normally - every file on disk
    /// already accounted for by a closed manifest chunk - must never be
    /// reported as holding anything to recover.
    func testNormalCompleteMeetingYieldsNoOrphans() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let micURL = try store.makeChunkURL(session: session, index: 0)
        try Data(repeating: 9, count: 5_000).write(to: micURL)
        let systemURL = try store.makeSystemChunkURL(session: session, index: 0)
        try Data(repeating: 9, count: 5_000).write(to: systemURL)
        try store.appendChunk(
            session: session,
            fileURL: micURL,
            startedAt: session.startedAt,
            endedAt: session.startedAt.addingTimeInterval(30),
            systemFileURL: systemURL
        )

        XCTAssertTrue(MeetingRecovery.orphans(in: store).isEmpty)
    }

    /// The exact fallback the two real meetings need: the mic lane's own
    /// file is nothing but its header (unrecoverable - see the "only a
    /// header" test above), but the system lane's file holds real audio.
    /// `recover` must not throw the chunk away the way a live
    /// `finishChunk()` discard would - it has no next chunk to fall back
    /// on - and instead uses the system file in the chunk's required
    /// `fileName` slot.
    func testRecoversViaSystemLaneWhenMicLaneIsUnrecoverable() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession(now: Date(timeIntervalSince1970: 1_700_000_000))

        let audioDirectory = store.directory(for: session).appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try unfinalizedWave(realPayloadBytes: 0).write(to: audioDirectory.appendingPathComponent("0001.wav"))
        // The system lane reserves the same slack the mic lane does while
        // still open (see the implementation report's hex dump of the real
        // `0001-system.wav`) - the default `reservedHeader` mirrors that.
        try unfinalizedWave(realPayloadBytes: 2_000).write(to: audioDirectory.appendingPathComponent("0001-system.wav"))

        let orphans = MeetingRecovery.orphans(in: store)
        XCTAssertEqual(orphans.count, 1)
        let orphan = try XCTUnwrap(orphans.first)
        XCTAssertEqual(orphan.chunks.count, 1)
        XCTAssertNil(orphan.chunks.first?.micURL, "the header-only mic file must not be treated as recoverable")
        XCTAssertNotNil(orphan.chunks.first?.systemURL)

        let recovered = MeetingRecovery.recover(orphan, store: store)
        XCTAssertEqual(recovered.count, 1)
        let chunk = try XCTUnwrap(recovered.first)
        XCTAssertEqual(chunk.fileName, "audio/0001-system.wav")
        XCTAssertNil(chunk.systemFileName)
    }

    /// The exact inverse of `PartialWaveFile.repaired`'s two writes: reverts
    /// the RIFF and data chunk sizes to the "never got to rewrite its own
    /// length" state, using `dataChunkOffset` itself (unaffected by what is
    /// currently written in either size field) to find where. Same byte
    /// count in and out - a repair never changes the file's size, only two
    /// four-byte fields inside it - so this is safe to run on a **copy** of
    /// a chunk file regardless of whether that copy is currently repaired
    /// or still broken: applied to an already-broken copy it just rewrites
    /// the same two values back, and applied to a repaired one it puts the
    /// pre-repair bytes back exactly.
    ///
    /// Exists only for `testRecoversTheTwoRealCrashedMeetings` below, to
    /// re-arm a real crashed file's header on its temp copy for a fresh
    /// recovery pass even if the real source has, by the time this test
    /// runs, already been healed by some other process on this machine -
    /// this project's own tree is edited by more than one agent at once
    /// (see this repo's own working instructions), and another agent's
    /// independent recovery pass reaching these same two real meetings
    /// first is exactly that: not a bug in either implementation.
    private func unrepaired(_ data: Data) throws -> Data {
        guard let dataChunkOffset = PartialWaveFile.dataChunkOffset(in: data) else {
            throw XCTSkip("fixture is not a recognisable wave file")
        }
        var copy = data
        func write(_ value: UInt32, at offset: Int) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { raw in
                copy.replaceSubrange(offset..<(offset + 4), with: raw)
            }
        }
        write(UInt32(dataChunkOffset), at: 4)          // RIFF size: back to "just the reserved header"
        write(0, at: dataChunkOffset + 4)               // data chunk size: back to "nothing written yet"
        return copy
    }

    /// Runs recovery over a **copy** of the two real meetings this defect
    /// was measured against - never the originals - and reports how many
    /// seconds came back. Skips cleanly on any machine that does not carry
    /// these two specific meetings.
    ///
    /// The copy's manifest is reset to `"chunks": []` and its system-lane
    /// file's header is put back through `unrepaired` above before
    /// recovery runs, so this proves a fresh recovery either way: whether
    /// the real source still shows the original crash (manifest empty,
    /// header unfinalised) or something else on this machine already
    /// healed it since the defect was measured.
    func testRecoversTheTwoRealCrashedMeetings() throws {
        let realMeetingsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AED Whisper/Meetings", isDirectory: true)
        let meetingIDs = ["meeting-2026-09-04-141718", "meeting-2026-09-04-152750"]
        let sources = meetingIDs.map { realMeetingsRoot.appendingPathComponent($0, isDirectory: true) }
        for source in sources {
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw XCTSkip("real crashed meeting not present on this machine: \(source.lastPathComponent)")
            }
        }

        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (source, meetingID) in zip(sources, meetingIDs) {
            let destination = root.appendingPathComponent(meetingID, isDirectory: true)
            try FileManager.default.copyItem(at: source, to: destination)

            // Re-arm the copy - see `unrepaired`'s own doc comment - so this
            // test always exercises a fresh recovery, regardless of what
            // state the real source happens to be in right now.
            let manifestURL = destination.appendingPathComponent("manifest.json")
            let rawManifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL))
            var manifestJSON = try XCTUnwrap(rawManifest as? [String: Any])
            manifestJSON["chunks"] = []
            try JSONSerialization.data(withJSONObject: manifestJSON).write(to: manifestURL, options: .atomic)

            let systemAudioURL = destination.appendingPathComponent("audio/0001-system.wav")
            let brokenAgain = try unrepaired(Data(contentsOf: systemAudioURL))
            try brokenAgain.write(to: systemAudioURL, options: .atomic)
        }

        let store = MeetingStore(rootDirectory: root)
        let orphans = MeetingRecovery.orphans(in: store)
        XCTAssertEqual(orphans.count, 2, "expected both real crashed meetings to be found as orphaned")

        var totalSeconds: Double = 0
        for orphan in orphans.sorted(by: { $0.session.id < $1.session.id }) {
            let recoveredChunks = MeetingRecovery.recover(orphan, store: store)
            XCTAssertFalse(recoveredChunks.isEmpty, "\(orphan.session.id) recovered no chunks")

            let directory = store.directory(for: orphan.session)
            let seconds = recoveredChunks.reduce(into: 0.0) { total, chunk in
                total += MeetingAudio.duration(of: directory.appendingPathComponent(chunk.fileName))
            }
            totalSeconds += seconds
            print("RECOVERED \(orphan.session.id): \(recoveredChunks.count) chunk(s), \(String(format: "%.3f", seconds))s")

            XCTAssertEqual(store.chunks(session: orphan.session).count, recoveredChunks.count)
        }
        print("RECOVERED total: \(String(format: "%.3f", totalSeconds))s across \(orphans.count) meeting(s)")
        XCTAssertGreaterThan(totalSeconds, 0)

        // The whole point: the real files on disk were never opened for
        // writing anywhere above - only their copies under `root` were.
        for source in sources {
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        }
    }
}

/// A meeting whose chunks are all on record and which still has no
/// transcript is finished on the next launch. Measured 5 September: ten of
/// the twelve silent meetings were this shape, holding 73 minutes between
/// them, while only two were missing audio from the manifest at all.
extension MeetingRecoveryTests {
    func testAMeetingWithChunksAndNoTranscriptIsReportedUnfinished() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("unfinished-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession()
        let audio = store.directory(for: session).appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let file = audio.appendingPathComponent("0001.wav")
        try Data(count: 32_044).write(to: file)
        _ = try store.appendChunk(session: session, fileURL: file,
                                  startedAt: session.startedAt,
                                  endedAt: session.startedAt.addingTimeInterval(1),
                                  systemFileURL: nil)

        let unfinished = MeetingRecovery.unfinished(in: store)
        XCTAssertEqual(unfinished.count, 1)
        XCTAssertEqual(unfinished.first?.session.id, session.id)
        XCTAssertEqual(unfinished.first?.chunks.count, 1)

        // Once a transcript exists it is finished, and never reported again.
        try "{}\n".write(to: store.directory(for: session).appendingPathComponent("segments.jsonl"),
                         atomically: true, encoding: .utf8)
        XCTAssertTrue(MeetingRecovery.unfinished(in: store).isEmpty)
    }
}

/// A meeting is offered to recovery once; a marker stops it from being
/// retried on every launch (7 September, the five-minute spinner at start).
extension MeetingRecoveryTests {
    func testAnAttemptedMeetingIsNotOfferedAgain() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("attempted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(rootDirectory: root)
        let session = try store.startSession()
        let audio = store.directory(for: session).appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let file = audio.appendingPathComponent("0001.wav")
        try Data(count: 32_044).write(to: file)
        _ = try store.appendChunk(session: session, fileURL: file, startedAt: session.startedAt,
                                  endedAt: session.startedAt.addingTimeInterval(1), systemFileURL: nil)
        XCTAssertEqual(MeetingRecovery.unfinished(in: store).count, 1)
        MeetingRecovery.markAttempted(session, store: store)
        XCTAssertTrue(MeetingRecovery.unfinished(in: store).isEmpty)
    }
}
