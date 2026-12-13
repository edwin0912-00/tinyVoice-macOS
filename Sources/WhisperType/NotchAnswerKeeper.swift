import Foundation

/// F1 (31 October): a question asked on the call is answered from the
/// owner's notes, meetings and files without him typing it. Until this
/// existed the session retrieved sources for a question (D-20 tier 2), but
/// an `AssistantAnswer` was only ever built for a question typed into the
/// ask field, and the rows under the notch were built with `answer: nil`.
/// This names the next question to ask - once per question, one in flight,
/// the newest unasked first, nothing below the `answering` level - and
/// holds the answer while its question is still on the call: the answer
/// leaves with the question, which is the ribbon's "until the topic
/// changes".
struct NotchAnswerKeeper: Equatable {
    struct Request: Equatable {
        let anchor: String
        let question: String
    }

    struct Held: Equatable {
        let anchor: String
        let question: String
        let answer: AssistantAnswer
    }

    private(set) var current: Held?
    private(set) var inFlight: Request?
    private var asked: Set<String> = []
    /// F2: an answer the owner asked for himself stays until `unpin`, and
    /// nothing is asked on his behalf meanwhile.
    private(set) var pinned = false
    static let pinnedAnchor = "quiet-question"

    /// Every observation update passes through here: an answer whose
    /// question has left the call is dropped, and the next question to ask
    /// is returned, if there is one and nothing is in flight.
    mutating func observe(_ observations: AssistantObservations, level: AssistantLevel) -> Request? {
        let anchors = Self.anchors(in: observations)
        if let held = current, !pinned, !anchors.contains(held.anchor) { current = nil }
        guard level >= .answering, inFlight == nil, !pinned else { return nil }
        guard let next = observations.unansweredQuestions.last(where: { question in
            guard let anchor = question.anchorSegmentID else { return false }
            return !asked.contains(anchor)
        }), let anchor = next.anchorSegmentID else { return nil }
        let request = Request(anchor: anchor, question: next.segment.text)
        asked.insert(anchor)
        inFlight = request
        return request
    }

    /// The outcome of the ask in flight. A refusal keeps the question marked
    /// asked, so nothing retries in a loop; an answer is held only while its
    /// question is still on the call.
    mutating func record(_ outcome: AssistantAnswerOutcome, for request: Request, stillOnCall observations: AssistantObservations) {
        guard inFlight == request else { return }
        inFlight = nil
        guard case .answer(let answer) = outcome else { return }
        guard Self.anchors(in: observations).contains(request.anchor) else { return }
        current = Held(anchor: request.anchor, question: request.question, answer: answer)
    }

    /// F2: the owner's own question and its answer, held until `unpin`.
    mutating func pin(question: String, answer: AssistantAnswer) {
        current = Held(anchor: Self.pinnedAnchor, question: question, answer: answer)
        pinned = true
    }

    mutating func unpin() {
        guard pinned else { return }
        pinned = false
        current = nil
    }

    /// A meeting that ended takes its questions and answers with it.
    mutating func reset() {
        current = nil
        inFlight = nil
        asked = []
        pinned = false
    }

    private static func anchors(in observations: AssistantObservations) -> Set<String> {
        Set(observations.unansweredQuestions.compactMap(\.anchorSegmentID))
    }
}
