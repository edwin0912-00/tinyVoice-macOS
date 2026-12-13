import Foundation

/// Tier 3 of the brain (docs/ASSISTANT-DESIGN.md section 4, decision 85):
/// a small warm local model decides, per candidate moment, whether it is worth
/// showing, of what kind (clarification, contradiction, or open question),
/// and produces a callout of at most twelve words.
///
/// Tiers 1-2 produce candidate moments and retrieved snippets without a model.
/// This actor debounces candidate moments, ensuring at most one model call per
/// debounce interval (default 3 s), races the transport against a timeout
/// (default 2 s), and tolerantly parses the JSON verdict.

struct AssistantMomentSnippet: Sendable, Equatable {
    let source: String
    let text: String
    let segmentID: String?

    init(source: String, text: String, segmentID: String? = nil) {
        self.source = source
        self.text = text
        self.segmentID = segmentID
    }
}

struct AssistantMomentCandidate: Sendable, Equatable {
    let id: String
    let transcriptWindow: String
    let kindHints: [String]
    let snippets: [AssistantMomentSnippet]
    let segmentIDs: [String]

    init(
        id: String,
        transcriptWindow: String,
        kindHints: [String] = [],
        snippets: [AssistantMomentSnippet] = [],
        segmentIDs: [String] = []
    ) {
        self.id = id
        self.transcriptWindow = transcriptWindow
        self.kindHints = kindHints
        self.snippets = snippets
        self.segmentIDs = segmentIDs
    }
}

struct AssistantMomentVerdict: Sendable, Equatable {
    enum Kind: String, Sendable, Equatable, Codable, CaseIterable {
        case clarification
        case contradiction
        case openQuestion = "open_question"
    }

    let candidateID: String
    let kind: Kind
    let callout: String
    let propose: Bool
    var proposal: AssistantProposal? = nil

    init(candidateID: String, kind: Kind, callout: String, propose: Bool) {
        self.candidateID = candidateID
        self.kind = kind
        self.callout = callout
        self.propose = propose
    }
}

actor AssistantMomentClassifier {
    private let transport: any AssistantModelTransport
    private let model: String
    private let debounce: TimeInterval
    private let timeout: TimeInterval
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void

    private var generation: UInt64 = 0
    private var latestScopeSequence = -1
    private var latest: AssistantMomentCandidate?
    private var lastCallStartedAt: Date?

    init(
        transport: any AssistantModelTransport,
        model: String = "gemma4:e2b-it-qat",
        debounce: TimeInterval = 3,
        timeout: TimeInterval = 2,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) {
        self.transport = transport
        self.model = model
        self.debounce = debounce
        self.timeout = timeout
        self.now = now
        self.sleep = sleep
    }

    /// nil = nothing to show (model said no, or timed out, or answered badly, or was coalesced away).
    func classify(_ candidate: AssistantMomentCandidate, completionVerified: Bool = false, scopeSequence: Int? = nil,
                  shouldRun: @escaping @Sendable () async -> Bool = { true }) async -> AssistantMomentVerdict? {
        guard !Task.isCancelled, await shouldRun(), !Task.isCancelled else { return nil }
        if let scopeSequence {
            guard scopeSequence > latestScopeSequence else { return nil }
            latestScopeSequence = scopeSequence
        }
        generation += 1
        let myGeneration = generation
        latest = candidate
        // Verified thoughts need only a short coalescing window; legacy partials keep their debounce.
        await sleep(completionVerified ? min(debounce, 0.15) : debounce)
        guard !Task.isCancelled, await shouldRun(), myGeneration == generation,
              let current = latest else { return nil } // superseded: the newer waiter wins
        latest = nil
        lastCallStartedAt = now()
        let callTimeout = transport.minimumTimeout(timeout)
        let combined = transport.combinesProposal
        let request = AssistantChatRequest(
            model: model,
            system: Self.systemPrompt + (combined ? "\nWhen propose is true, also include proposal: {\"text\": string, \"citations\": [string]}. " + AssistantProposer.systemPrompt + " Keep the classifier fields and put the answer inside proposal. If show is false, omit proposal." : ""),
            user: Self.userPrompt(for: current) + (combined ? "\nCitable segment IDs: " + current.segmentIDs.joined(separator: ", ") : ""),
            jsonOutput: true,
            keepAlive: "30m",
            maxTokens: combined ? 240 : 80,
            timeout: callTimeout
        )
        let answer = await withTimeout(callTimeout) { [transport] in
            try await transport.chat(request)
        }   // nil on timeout or error, logged once, source "AssistantBrain"
        guard myGeneration == generation else { return nil }
        guard let answer else { return nil }
        var verdict = Self.parseVerdict(answer, candidateID: current.id)
        if combined, let classified = verdict, classified.propose,
           let data = Self.stripCodeFences(answer).data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let proposal = object["proposal"] as? [String: Any],
           let encoded = try? JSONSerialization.data(withJSONObject: proposal) {
            let request = AssistantProposalRequest(momentID: current.id, transcriptWindow: current.transcriptWindow,
                callout: classified.callout, kind: classified.kind.rawValue,
                snippets: current.snippets.map { .init(source: $0.source, text: $0.text, segmentID: $0.segmentID) },
                citableSegmentIDs: current.segmentIDs)
            verdict?.proposal = AssistantProposer.parseProposal(text: String(decoding: encoded, as: UTF8.self), request: request)
        }
        return verdict
    }

    private func withTimeout(
        _ timeout: TimeInterval,
        operation: @escaping @Sendable () async throws -> String
    ) async -> String? {
        let coordinator = TimeoutCoordinator()
        let opTask = Task {
            do {
                let res = try await operation()
                coordinator.complete(with: .success(res))
            } catch {
                coordinator.complete(with: .failure(error))
            }
        }
        let sleepTask = Task { [sleep] in
            await sleep(timeout)
            coordinator.complete(with: .timedOut)
        }

        let outcome = await coordinator.wait()
        opTask.cancel()
        sleepTask.cancel()

        switch outcome {
        case .success(let answer):
            return answer
        case .failure(let error):
            DebugLogger.shared.log("classifier call failed: \(error)", source: "AssistantBrain")
            return nil
        case .timedOut:
            DebugLogger.shared.log("classifier call timed out after \(timeout) s", source: "AssistantBrain")
            return nil
        }
    }

    static func userPrompt(for candidate: AssistantMomentCandidate) -> String {
        var parts: [String] = []
        parts.append("Transcript window:\n\(candidate.transcriptWindow)")
        if !candidate.kindHints.isEmpty {
            parts.append("Hints: \(candidate.kindHints.joined(separator: ", "))")
        }
        if !candidate.snippets.isEmpty {
            var snippetLines: [String] = ["Snippets:"]
            for snippet in candidate.snippets {
                snippetLines.append("- [\(snippet.source)] [id=\(snippet.segmentID ?? "no-id")] \(snippet.text)")
            }
            parts.append(snippetLines.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    static func parseVerdict(_ raw: String, candidateID: String) -> AssistantMomentVerdict? {
        let cleaned = stripCodeFences(raw)
        guard let data = cleaned.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data),
              let dict = jsonObject as? [String: Any] else {
            DebugLogger.shared.log("classifier malformed JSON response", source: "AssistantBrain")
            return nil
        }

        guard let show = dict["show"] as? Bool else {
            DebugLogger.shared.log("classifier missing or invalid 'show' field", source: "AssistantBrain")
            return nil
        }
        guard show else { return nil }

        guard let kindStr = dict["kind"] as? String,
              let kind = AssistantMomentVerdict.Kind(rawValue: kindStr) else {
            DebugLogger.shared.log("classifier missing or unknown 'kind' field", source: "AssistantBrain")
            return nil
        }

        guard let calloutRaw = dict["callout"] as? String else {
            DebugLogger.shared.log("classifier missing 'callout' string", source: "AssistantBrain")
            return nil
        }

        guard let callout = sanitizeCallout(calloutRaw) else {
            DebugLogger.shared.log("classifier callout empty after sanitization", source: "AssistantBrain")
            return nil
        }

        let propose = dict["propose"] as? Bool ?? false
        return AssistantMomentVerdict(candidateID: candidateID, kind: kind, callout: callout, propose: propose)
    }

    static func stripCodeFences(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            } else {
                text = String(text.dropFirst(3))
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open <= close {
            return String(text[open...close])
        }
        return text
    }

    static func sanitizeCallout(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotePairs: [(Character, Character)] = [
            ("\"", "\""),
            ("'", "'"),
            ("“", "”"),
            ("«", "»"),
            ("‘", "’")
        ]
        for (open, close) in quotePairs {
            if text.count >= 2, text.first == open, text.last == close {
                text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        guard !text.isEmpty else { return nil }
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return nil }
        if words.count > 12 {
            return words.prefix(12).joined(separator: " ")
        }
        return words.joined(separator: " ")
    }

    static let systemPrompt = """
    You are a strict JSON classifier for a live meeting.
    Decide whether the final transcript sentence needs a small callout.
    Show every direct unanswered question, including a very short question.
    Also show a meaningful refinement of an earlier unanswered question/request
    in the supplied transcript, using its updated requirement; kind is clarification.
    Show a contradiction when the final sentence challenges, reverses, or
    warns against what a retrieved snippet says, even without the word "no".
    When the snippet and transcript conflict, kind must be "contradiction",
    even when the transcript is also phrased as a question.
    Hide greetings, acknowledgements, praise, filler, and ordinary small talk.
    Use the transcript language for the callout. Never invent facts.

    Return exactly one JSON object. Types are mandatory:
    {"show":true or false,"kind":"clarification" or "contradiction" or "open_question","callout":"1 to 12 words","propose":true or false}
    Never use 0 or 1 for a boolean. Never put text in propose.

    Direct question example:
    Input: "Коли реліз?"
    Output: {"show":true,"kind":"open_question","callout":"Коли плануємо реліз?","propose":true}

    Small talk example:
    Input: "Окей, супер, дякую."
    Output: {"show":false,"kind":"clarification","callout":"","propose":false}

    Contradiction example:
    Snippet: "The workflow works for the team."
    Input: "There is a real risk it will not work in practice."
    Output: {"show":true,"kind":"contradiction","callout":"Перевірити ризик проти попереднього твердження","propose":true}

    Failed-outcome contradiction example:
    Snippet: "The documents are ready for travel."
    Input: "They did not let him cross the border."
    Output: {"show":true,"kind":"contradiction","callout":"Документи були, але перетин не дозволили","propose":true}
    """
}

private final class TimeoutCoordinator: @unchecked Sendable {
    enum Outcome {
        case success(String)
        case failure(Error)
        case timedOut
    }

    private let lock = NSLock()
    private var completed = false
    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?

    func complete(with outcome: Outcome) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        if let cont = self.continuation {
            self.continuation = nil
            lock.unlock()
            cont.resume(returning: outcome)
        } else {
            self.outcome = outcome
            lock.unlock()
        }
    }

    func wait() async -> Outcome {
        await withCheckedContinuation { cont in
            lock.lock()
            if let outcome = self.outcome {
                lock.unlock()
                cont.resume(returning: outcome)
            } else {
                self.continuation = cont
                lock.unlock()
            }
        }
    }
}
