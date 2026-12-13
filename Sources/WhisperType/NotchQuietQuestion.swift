import Foundation

/// F2 (31 October): during a meeting the dictation key no longer refuses
/// ("Meeting Mode is using the microphone"); held, it collects what the
/// owner says into the meeting's own mic lane - the live transcript is
/// already listening - and on release the words become a question to the
/// assistant. The answer goes to the ribbon under the notch, nothing is
/// pasted anywhere, and the guest hears nothing different.
///
/// Times are the meeting's own milliseconds (`MeetingSegment.startMs`).
/// Speech that began `leadMs` before the key counts: a person starts
/// talking a beat before they press. After release, `graceSeconds` lets
/// the last phrase arrive from the transcriber before the question is sent.
struct NotchQuietQuestion: Equatable {
    static let leadMs = 600
    static let tailMs = 1_500
    static let graceSeconds: TimeInterval = 2.5

    let startedAtMs: Int
    private(set) var endedAtMs: Int?
    private var segments: [String: MeetingSegment] = [:]

    init(startedAtMs: Int) {
        self.startedAtMs = startedAtMs
    }

    /// Mic-lane speech inside the window; a partial and the final phrase
    /// that replaces it share a segment id or overlap in time, and `text`
    /// prefers the final.
    mutating func offer(_ segment: MeetingSegment) {
        guard segment.lane == .mic, segment.endMs >= startedAtMs - Self.leadMs else { return }
        if let end = endedAtMs, segment.startMs > end + Self.tailMs { return }
        segments[segment.segmentID] = segment
    }

    mutating func end(atMs: Int) {
        endedAtMs = atMs
    }

    var text: String {
        let all = segments.values.sorted { $0.startMs < $1.startMs }
        let finals = all.filter { !$0.isPartial }
        let kept = all.filter { segment in
            !segment.isPartial || !finals.contains { final in final.startMs <= segment.endMs && segment.startMs <= final.endMs }
        }
        return kept.map { $0.displayText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

enum NotchQuietQuestionWording {
    static func listening(_ code: String?) -> String {
        switch code {
        case "ru": return "слушаю вопрос…"
        case "en": return "listening for your question…"
        default: return "слухаю питання…"
        }
    }

    static func nothingHeard(_ code: String?) -> String {
        switch code {
        case "ru": return "вопрос не услышал"
        case "en": return "no question heard"
        default: return "питання не почув"
        }
    }

    static func refused(_ code: String?) -> String {
        switch code {
        case "ru": return "помощник выключен: включи уровень «answering»"
        case "en": return "the assistant is off: set the level to answering"
        default: return "помічник вимкнений: увімкни рівень «answering»"
        }
    }
}
