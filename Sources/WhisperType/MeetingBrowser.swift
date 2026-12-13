import Foundation

/// One row in the meeting list: everything the browser needs to draw a line
/// about a meeting without reading its transcript.
struct MeetingSummaryRow: Equatable {
    let meetingID: String
    let startedAt: Date
    let duration: TimeInterval
    let segmentCount: Int
    let speakerCount: Int
    let hasSummary: Bool
    let hasSystemLane: Bool
}

/// Reads past meetings back for a human: the list of them, one meeting's
/// transcript, and where any given line's audio actually lives on disk.
///
/// Model only - `MeetingWindowController` is the only thing that draws it.
/// Everything here goes through `MeetingStore`; nothing writes anything.
final class MeetingBrowser {
    private let store: MeetingStore
    private let fileManager: FileManager

    init(store: MeetingStore = MeetingStore(), fileManager: FileManager = .default) {
        self.store = store
        self.fileManager = fileManager
    }

    /// Every meeting on disk, newest first.
    func meetings() -> [MeetingSummaryRow] {
        store.allMeetingIDs().compactMap(summarize)
    }

    /// One meeting's transcript, in the order it was actually spoken -
    /// straight through to `MeetingStore.transcript(for:)`, which is already
    /// sorted by `startMs`. A meeting with no segments (recorded before
    /// segments existed, or one that never produced any) simply returns `[]`.
    func transcript(for meetingID: String) -> [MeetingSegment] {
        store.transcript(for: meetingID)
    }

    /// Where a segment's audio lives, and how far into that file to seek.
    ///
    /// `segment.startMs` is relative to the *meeting*
    /// (`MeetingSession.startedAt`), but a meeting's audio is split across
    /// many per-chunk files, one file per lane per chunk. This walks the
    /// manifest's chunks that actually carry the segment's own lane, each
    /// contributing the meeting-relative window
    /// `[chunk.startedAt - session.startedAt, chunk.endedAt - session.startedAt)`
    /// computed from that chunk's own `startedAt`/`endedAt` - the one clock
    /// both lanes share (CLAUDE.md: "one chunk, one clock") - and returns the
    /// chunk whose window contains `startMs`, plus how far into that window
    /// the segment starts.
    ///
    /// A segment sitting exactly on a boundary - `startMs` equal to one
    /// chunk's end and the next chunk's start - resolves to the *later*
    /// chunk: the window test is `>= start && < end`, the same half-open
    /// convention `MeetingCoordinator.boundary(containing:)` already uses for
    /// the system lane's own turn-to-chunk mapping, so a browsed timestamp
    /// and a recorded one never disagree about which chunk owns an instant.
    ///
    /// `nil` when there is no manifest for the meeting, no chunk carries this
    /// segment's lane at all, or the chunk resolved for `startMs` has no file
    /// on disk.
    func audioLocation(for segment: MeetingSegment, meetingID: String) -> (url: URL, offsetSeconds: Double)? {
        guard let session = store.session(forMeetingID: meetingID) else { return nil }

        let windows: [(chunkStartMs: Int, chunkEndMs: Int, fileName: String)] = store.chunks(session: session)
            .sorted { $0.index < $1.index }
            .compactMap { chunk in
                let fileName: String
                switch segment.lane {
                case .mic:
                    fileName = chunk.fileName
                case .system:
                    guard let systemFileName = chunk.systemFileName else { return nil }
                    fileName = systemFileName
                }
                return (
                    Self.milliseconds(from: session.startedAt, to: chunk.startedAt),
                    Self.milliseconds(from: session.startedAt, to: chunk.endedAt),
                    fileName
                )
            }
        guard !windows.isEmpty else { return nil }

        // The ordinary case: startMs falls inside exactly one chunk's window.
        // If it lands after every window (the meeting ran slightly past its
        // last recorded chunk boundary) it clamps to the last chunk that had
        // already started; if it somehow lands before the first chunk even
        // began, it clamps to the first. Both are defensive - real segments
        // are built from these same chunks - not paths a normal meeting hits.
        let target = windows.first { segment.startMs >= $0.chunkStartMs && segment.startMs < $0.chunkEndMs }
            ?? windows.last { segment.startMs >= $0.chunkStartMs }
            ?? windows.first

        guard let target else { return nil }

        let url = store.directory(forMeetingID: meetingID).appendingPathComponent(target.fileName)
        guard fileManager.fileExists(atPath: url.path) else { return nil }

        let offsetMs = max(0, segment.startMs - target.chunkStartMs)
        return (url, Double(offsetMs) / 1000.0)
    }

    /// The meeting's very first mic-lane chunk, for the transcript empty
    /// state's "Play the recording" - there is no segment to hand
    /// `audioLocation(for:meetingID:)` when a meeting has none, so this
    /// looks the chunk up directly from the manifest instead.
    ///
    /// `nil` when there is no manifest, no chunk was ever recorded, or the
    /// first chunk's file is not on disk.
    func firstChunkAudioURL(for meetingID: String) -> URL? {
        guard let session = store.session(forMeetingID: meetingID) else { return nil }
        guard let first = store.chunks(session: session).min(by: { $0.index < $1.index }) else { return nil }
        let url = store.directory(forMeetingID: meetingID).appendingPathComponent(first.fileName)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Private

    private func summarize(meetingID: String) -> MeetingSummaryRow? {
        guard let session = store.session(forMeetingID: meetingID) else { return nil }
        let segments = store.transcript(for: meetingID)
        let chunks = store.chunks(session: session)

        let duration: TimeInterval
        if let endedAt = session.endedAt {
            duration = max(0, endedAt.timeIntervalSince(session.startedAt))
        } else if let lastChunkEnd = chunks.map(\.endedAt).max() {
            // A meeting that never got a clean `finish()` - crashed, or is
            // still recording - has no `endedAt`; the last chunk it managed
            // to write stands in for how long it ran.
            duration = max(0, lastChunkEnd.timeIntervalSince(session.startedAt))
        } else {
            duration = 0
        }

        let summaryURL = store.directory(forMeetingID: meetingID).appendingPathComponent("summary.md")

        return MeetingSummaryRow(
            meetingID: meetingID,
            startedAt: session.startedAt,
            duration: duration,
            segmentCount: segments.count,
            speakerCount: Set(segments.map(\.speakerID)).count,
            hasSummary: fileManager.fileExists(atPath: summaryURL.path),
            hasSystemLane: chunks.contains { $0.systemFileName != nil }
        )
    }

    private static func milliseconds(from start: Date, to date: Date) -> Int {
        Int((date.timeIntervalSince(start) * 1000).rounded())
    }

    /// The summary a meeting produced, if it produced one. This is the artifact
    /// a person actually wants after a call - the transcript is the evidence
    /// under it - so it should not be something you have to find in Finder.
    func summaryText(for meetingID: String) -> String? {
        let url = store.directory(forMeetingID: meetingID).appendingPathComponent("summary.md")
        return try? String(contentsOf: url, encoding: .utf8)
    }
}
