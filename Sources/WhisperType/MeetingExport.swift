import Foundation

/// The formats one meeting can be exported to.
enum MeetingExportFormat: String, CaseIterable, Equatable {
    case markdown
    case json
    case srt
    case vtt

    /// The conventional file extension for this format, for callers building
    /// a save-panel default filename.
    var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .json: return "json"
        case .srt: return "srt"
        case .vtt: return "vtt"
        }
    }
}

enum MeetingExportError: Error, Equatable {
    /// There is no manifest on disk for this meeting id at all - not "zero
    /// segments" (which exports a valid, empty file), but no meeting.
    case meetingNotFound(String)
}

/// Turns one stored meeting into a file a human, or another tool, can read:
/// Markdown for a person, JSON for round-tripping the raw segments, SRT and
/// VTT for a captioning tool.
///
/// Read-only over `MeetingStore`, the same way `MeetingBrowser` is - nothing
/// here writes back into a meeting's own directory. `directory` is a plain,
/// already-loaded `SpeakerDirectory` rather than something this type reloads
/// itself, so a test never has to touch the real speakers file to exercise
/// name resolution; production call sites pass a freshly loaded one, the same
/// way `MeetingWindowController` already does for its own speaker labels.
final class MeetingExport {
    private let store: MeetingStore
    private let directory: SpeakerDirectory

    init(store: MeetingStore = MeetingStore(), directory: SpeakerDirectory = SpeakerDirectory.load()) {
        self.store = store
        self.directory = directory
    }

    // MARK: - Public API

    /// Renders one meeting in the given format and writes it to `url`.
    func export(meetingID: String, as format: MeetingExportFormat, to url: URL) throws {
        let text = try exportText(meetingID: meetingID, as: format)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Renders one meeting in the given format, without touching disk beyond
    /// what `MeetingStore` itself reads. Used directly by tests, and by the
    /// window controller for previewing before a save panel commits to a
    /// location.
    func exportText(meetingID: String, as format: MeetingExportFormat) throws -> String {
        guard let session = store.session(forMeetingID: meetingID) else {
            throw MeetingExportError.meetingNotFound(meetingID)
        }
        // `MeetingStore.transcript(for:)` is already sorted by `startMs` -
        // the timeline every format below renders in.
        let segments = store.transcript(for: meetingID)
        let duration = durationSeconds(session: session)

        switch format {
        case .markdown:
            return markdownText(session: session, segments: segments, durationSeconds: duration)
        case .json:
            return try jsonText(session: session, segments: segments, durationSeconds: duration)
        case .srt:
            return srtText(segments: segments)
        case .vtt:
            return vttText(segments: segments)
        }
    }

    // MARK: - Markdown

    private func markdownText(session: MeetingSession, segments: [MeetingSegment], durationSeconds: Double) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short

        var lines = [
            "# Meeting - \(dateFormatter.string(from: session.startedAt))",
            "",
            "Duration: \(Self.formatDurationHMS(seconds: durationSeconds))",
            ""
        ]

        if segments.isEmpty {
            lines.append("_No dialogue recorded._")
        } else {
            for segment in segments {
                lines.append("[\(Self.formatClock(ms: segment.startMs))] \(speakerLabel(segment)): \(segment.displayText)")
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - JSON

    /// The envelope wrapped around the raw segments: enough to make sense of
    /// them without re-reading the meeting's manifest, plus the segments
    /// exactly as `MeetingStore` would hand them back - so a consumer that
    /// only cares about `segments` can decode that key straight into
    /// `[MeetingSegment]` and get the same values that are on disk.
    struct Envelope: Codable, Equatable {
        let meetingID: String
        let startedAt: Date
        let durationSeconds: Double
        let speakers: [Speaker]
        let segments: [MeetingSegment]

        struct Speaker: Codable, Equatable {
            let speakerID: String
            let displayName: String

            enum CodingKeys: String, CodingKey {
                case speakerID = "speaker_id"
                case displayName = "display_name"
            }
        }

        enum CodingKeys: String, CodingKey {
            case meetingID = "meeting_id"
            case startedAt = "started_at"
            case durationSeconds = "duration_seconds"
            case speakers
            case segments
        }
    }

    private func jsonText(session: MeetingSession, segments: [MeetingSegment], durationSeconds: Double) throws -> String {
        let envelope = Envelope(
            meetingID: session.id,
            startedAt: session.startedAt,
            durationSeconds: durationSeconds,
            speakers: uniqueSpeakers(segments: segments),
            segments: segments
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(envelope)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - SRT / VTT

    /// One caption cue: an index (SRT only), a start/end in meeting-relative
    /// milliseconds, and the text to show.
    ///
    /// `startMs`/`endMs` here are **not** re-derived from chunk boundaries -
    /// `segment.startMs`/`endMs` are already meeting-relative (the same fact
    /// `MeetingBrowser.audioLocation` leans on), so a cue's time is the
    /// segment's own time, unmodified. Re-deriving it from `chunkIndex` or a
    /// chunk's own window is exactly the kind of off-by-one-chunk bug this
    /// type must not reintroduce.
    private struct Cue {
        let index: Int
        let startMs: Int
        let endMs: Int
        let text: String
    }

    /// Builds the cue list from stored segments, applying the one correction
    /// this exporter makes to the input: a zero-length or negative-length
    /// segment (`endMs <= startMs`) is **clamped** to a minimal 1 ms cue
    /// rather than dropped or merged. Dropping would silently lose whatever
    /// was actually said in that segment - the transcript is the source of
    /// truth (CLAUDE.md) - and merging would fold two distinct segment ids
    /// into one cue with no clean way to represent that in SRT/VTT. Clamping
    /// keeps every segment visible as its own cue with a valid, positive
    /// duration.
    ///
    /// Overlapping segments (two lanes talking at once - a normal thing in a
    /// two-lane meeting) are **left overlapping**: each keeps its own cue,
    /// unmodified, in start-time order. Overlapping cues are valid SRT/VTT
    /// (players commonly stack them), and merging or reordering them would
    /// lose the fact that two people spoke at the same time.
    private func cues(from segments: [MeetingSegment]) -> [Cue] {
        segments.enumerated().map { offset, segment in
            let start = max(0, segment.startMs)
            let end = segment.endMs > segment.startMs ? segment.endMs : segment.startMs + 1
            return Cue(index: offset + 1, startMs: start, endMs: end, text: "\(speakerLabel(segment)): \(segment.displayText)")
        }
    }

    private func srtText(segments: [MeetingSegment]) -> String {
        let blocks = cues(from: segments).map { cue in
            "\(cue.index)\n\(Self.srtTimestamp(ms: cue.startMs)) --> \(Self.srtTimestamp(ms: cue.endMs))\n\(cue.text)"
        }
        guard !blocks.isEmpty else { return "" }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    private func vttText(segments: [MeetingSegment]) -> String {
        let blocks = cues(from: segments).map { cue in
            "\(Self.vttTimestamp(ms: cue.startMs)) --> \(Self.vttTimestamp(ms: cue.endMs))\n\(cue.text)"
        }
        guard !blocks.isEmpty else { return "WEBVTT\n" }
        return "WEBVTT\n\n" + blocks.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Shared helpers

    /// Resolves a segment's speaker to a human name where its `profileID`
    /// resolves in the directory, and to the diarizer's own neutral label
    /// (`"You"`, `"Speaker 1"`, ...) otherwise - the same resolution
    /// `MeetingWindowController.speakerLabel(for:)` already does for the
    /// browser window, kept as its own copy here so this file never has to
    /// reach into a view controller to stay correct.
    private func speakerLabel(_ segment: MeetingSegment) -> String {
        if let profileID = segment.profileID,
           let name = directory.speakers.first(where: { $0.id == profileID })?.name,
           !name.isEmpty {
            return name
        }
        return segment.speakerID
    }

    /// Every distinct speaker in the meeting, in the order each first
    /// speaks, resolved the same way `speakerLabel` resolves cue text - the
    /// JSON envelope's speaker list should never disagree with the names the
    /// other three formats print.
    private func uniqueSpeakers(segments: [MeetingSegment]) -> [Envelope.Speaker] {
        var seen = Set<String>()
        var result: [Envelope.Speaker] = []
        for segment in segments where seen.insert(segment.speakerID).inserted {
            result.append(Envelope.Speaker(speakerID: segment.speakerID, displayName: speakerLabel(segment)))
        }
        return result
    }

    /// A meeting's duration: `endedAt - startedAt` when the meeting was
    /// cleanly finished, otherwise the last recorded chunk's own end (a
    /// meeting that crashed or is still recording), otherwise zero for a
    /// meeting with no chunks at all. The same fallback
    /// `MeetingBrowser.summarize` already uses for its row, kept as its own
    /// copy here rather than reaching into that type's private helper.
    private func durationSeconds(session: MeetingSession) -> Double {
        if let endedAt = session.endedAt {
            return max(0, endedAt.timeIntervalSince(session.startedAt))
        }
        if let lastChunkEnd = store.chunks(session: session).map(\.endedAt).max() {
            return max(0, lastChunkEnd.timeIntervalSince(session.startedAt))
        }
        return 0
    }

    private static func formatClock(ms: Int) -> String {
        let totalSeconds = max(0, ms / 1000)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private static func formatDurationHMS(seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, secs)
    }

    static func srtTimestamp(ms: Int) -> String {
        formatTimestamp(ms: ms, fraction: ",")
    }

    static func vttTimestamp(ms: Int) -> String {
        formatTimestamp(ms: ms, fraction: ".")
    }

    private static func formatTimestamp(ms: Int, fraction: String) -> String {
        let clamped = max(0, ms)
        let hours = clamped / 3_600_000
        let minutes = (clamped % 3_600_000) / 60_000
        let seconds = (clamped % 60_000) / 1000
        let millis = clamped % 1000
        return String(format: "%02d:%02d:%02d\(fraction)%03d", hours, minutes, seconds, millis)
    }
}
