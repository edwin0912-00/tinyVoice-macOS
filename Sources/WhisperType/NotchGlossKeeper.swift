import Foundation

/// F6 (31 October): a question asked on the call in another language gets
/// a one-line gloss in the owner's language under it, so he reads the
/// point of the question while the guest is still talking. Only questions
/// (`unansweredQuestion` rows) in the other script get one - once each,
/// one translation in flight, the newest first - and a gloss leaves with
/// its question. The target is the meeting language when it is set in the
/// Meeting tab, else Ukrainian, the owner's.
struct NotchGlossKeeper: Equatable {
    struct Request: Equatable {
        let anchor: String
        let text: String
        let target: String
    }

    private(set) var glosses: [String: String] = [:]
    private(set) var inFlight: Request?
    private var asked: Set<String> = []

    static func target(meetingLanguageCode: String?) -> String {
        switch meetingLanguageCode {
        case "ru": return "ru"
        case "en": return "en"
        default: return "uk"
        }
    }

    /// Cyrillic questions need no gloss for a Ukrainian or Russian reader;
    /// Latin ones do. For an English target it is the other way round.
    static func needsGloss(_ text: String, target: String) -> Bool {
        guard text.contains(where: \.isLetter) else { return false }
        let detected = NotchRibbonWording.language(of: text)
        let cyrillic = detected == .ukrainian || detected == .russian
        return target == "en" ? cyrillic : !cyrillic
    }

    static func prompt(for request: Request) -> String {
        let name = ["uk": "Ukrainian", "ru": "Russian", "en": "English"][request.target] ?? "Ukrainian"
        return "Translate this question from a live call into \(name). Keep names, numbers and dates as they are. "
            + "Reply with the translation only: one line, no quotes, no comment.\n\n\(request.text)"
    }

    mutating func observe(_ observations: AssistantObservations, level: AssistantLevel, target: String) -> Request? {
        let anchors = Set(observations.unansweredQuestions.compactMap(\.anchorSegmentID))
        glosses = glosses.filter { anchors.contains($0.key) }
        guard level >= .watching, inFlight == nil else { return nil }
        guard let next = observations.unansweredQuestions.last(where: { question in
            guard let anchor = question.anchorSegmentID, !asked.contains(anchor) else { return false }
            return Self.needsGloss(question.segment.text, target: target)
        }), let anchor = next.anchorSegmentID else { return nil }
        asked.insert(anchor)
        let request = Request(anchor: anchor, text: next.segment.text, target: target)
        inFlight = request
        return request
    }

    mutating func record(_ gloss: String?, for request: Request, stillOnCall observations: AssistantObservations) {
        guard inFlight == request else { return }
        inFlight = nil
        guard let gloss = gloss?.trimmingCharacters(in: .whitespacesAndNewlines), !gloss.isEmpty else { return }
        guard observations.unansweredQuestions.contains(where: { $0.anchorSegmentID == request.anchor }) else { return }
        glosses[request.anchor] = gloss
    }

    mutating func reset() {
        glosses = [:]
        inFlight = nil
        asked = []
    }
}
