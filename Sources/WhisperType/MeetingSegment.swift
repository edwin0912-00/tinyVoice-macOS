import Foundation

/// Which capture path a segment came from: the local microphone, or system
/// audio (the other participants).
enum Lane: String, Codable, Equatable {
    case mic
    case system
}

/// A single segment-level transcript record for a meeting.
///
/// Unlike `MeetingTranscript` (one row per audio chunk), a `MeetingSegment`
/// is meant to represent one speaker turn / utterance, with a stable
/// identity that survives later human edits to the text.
struct MeetingSegment: Codable, Equatable {
    let segmentID: String
    let meetingID: String
    let speakerID: String
    var profileID: String?
    let startMs: Int
    let endMs: Int
    let text: String
    var textEdited: String?
    let language: String?
    let sttConfidence: Double?
    let diarizationConfidence: Double?
    let isPartial: Bool
    let lane: Lane
    let chunkIndex: Int

    enum CodingKeys: String, CodingKey {
        case segmentID = "segment_id"
        case meetingID = "meeting_id"
        case speakerID = "speaker_id"
        case profileID = "profile_id"
        case startMs = "start_ms"
        case endMs = "end_ms"
        case text
        case textEdited = "text_edited"
        case language
        case sttConfidence = "stt_confidence"
        case diarizationConfidence = "diarization_confidence"
        case isPartial = "is_partial"
        case lane
        case chunkIndex = "chunk_index"
    }

    /// The text to show a user: a human correction if one exists, otherwise
    /// whatever the recogniser produced.
    var displayText: String {
        textEdited ?? text
    }

    /// Builds a stable, content-independent id for a segment. The id is
    /// derived only from the meeting, lane, and ordinal position within that
    /// lane, so editing `text`/`text_edited` later never changes it.
    static func id(meetingID: String, lane: Lane, ordinal: Int) -> String {
        "\(meetingID)-\(lane.rawValue)-\(String(format: "%04d", ordinal))"
    }
}
