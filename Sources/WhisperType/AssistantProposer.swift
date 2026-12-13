import Foundation

/// A single snippet retrieved from memory (tier 2 search) to provide context for tier 4 proposals.
struct AssistantProposalSnippet: Sendable, Equatable {
    let source: String
    let text: String
    let segmentID: String?

    init(source: String, text: String, segmentID: String? = nil) {
        self.source = source
        self.text = text
        self.segmentID = segmentID
    }
}

/// The input payload for tier 4 brain proposals. Self-contained to avoid coupling
/// with tier-3 classification types being developed concurrently.
struct AssistantProposalRequest: Sendable, Equatable {
    typealias Snippet = AssistantProposalSnippet

    let momentID: String
    let transcriptWindow: String
    let callout: String
    let kind: String
    let snippets: [AssistantProposalSnippet]
    let citableSegmentIDs: [String]

    init(
        momentID: String,
        transcriptWindow: String,
        callout: String,
        kind: String,
        snippets: [AssistantProposalSnippet],
        citableSegmentIDs: [String]
    ) {
        self.momentID = momentID
        self.transcriptWindow = transcriptWindow
        self.callout = callout
        self.kind = kind
        self.snippets = snippets
        self.citableSegmentIDs = citableSegmentIDs
    }
}

/// The proposed question or answer produced by the tier 4 big model, with citations.
struct AssistantProposal: Sendable, Equatable {
    let momentID: String
    let text: String
    let citations: [String]

    init(momentID: String, text: String, citations: [String]) {
        self.momentID = momentID
        self.text = text
        self.citations = citations
    }
}

/// Tier 4 of the meeting brain (design section 4, D-20): asynchronous big local model proposer.
/// Runs only when tier 3 requests a proposal. Executes at most one call in flight; newer moments
/// supersede older ones immediately via task cancellation and a monotonic generation counter.
actor AssistantProposer {
    private let transport: any AssistantModelTransport
    private let model: String
    private let timeout: TimeInterval
    private let sleep: @Sendable (TimeInterval) async -> Void

    private var currentGeneration: UInt64 = 0
    private var latestScopeSequence: Int = -1
    private var cancelledThroughScopeSequence: Int = -1
    private var inFlightContinuation: CheckedContinuation<AssistantProposal?, Never>?
    private var transportTask: Task<String, Error>?
    private var timeoutTask: Task<Void, Never>?

    static let systemPrompt = """
    The assistant is on a live call. Given the transcript window, the callout the user already sees, its kind, and retrieved snippets with IDs, propose either the one question the user should ask now, or the direct answer if the snippets contain it. Write in the language of the transcript. Cite only the given segment IDs. Answer only one JSON object: {"text": string, "citations": [string]}. Never invent facts. Keep the text under 40 words.
    """

    init(
        transport: any AssistantModelTransport,
        model: String = "gemma4:12b-it-qat",
        timeout: TimeInterval = 20,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) {
        self.transport = transport
        self.model = model
        self.timeout = timeout
        self.sleep = sleep
    }

    /// One in flight. A new call supersedes the previous one: the older returns nil as soon
    /// as the newer starts, and the older transport call is cancelled so late results never land.
    func propose(_ request: AssistantProposalRequest, scopeSequence: Int? = nil,
                 shouldRun: @escaping @Sendable () async -> Bool = { true }) async -> AssistantProposal? {
        guard !Task.isCancelled, await shouldRun(), !Task.isCancelled else { return nil }
        if let scopeSequence {
            guard scopeSequence > cancelledThroughScopeSequence,
                  scopeSequence > latestScopeSequence else { return nil }
            latestScopeSequence = scopeSequence
        }

        cancelInFlight()

        currentGeneration += 1
        let generation = currentGeneration

        let callTimeout = transport.minimumTimeout(timeout)
        let chatRequest = AssistantChatRequest(
            model: model,
            system: Self.systemPrompt,
            user: Self.buildUserPrompt(request),
            jsonOutput: true,
            keepAlive: "10m",
            maxTokens: 160,
            timeout: callTimeout
        )

        let capturedTransport = self.transport
        let capturedSleep = self.sleep
        let capturedTimeout = callTimeout

        let tTask = Task {
            guard !Task.isCancelled, await shouldRun() else { throw CancellationError() }
            return try await capturedTransport.chat(chatRequest)
        }
        self.transportTask = tTask

        let timeTask = Task {
            await capturedSleep(capturedTimeout)
        }
        self.timeoutTask = timeTask

        Task { [weak self, tTask] in
            do {
                let answer = try await tTask.value
                await self?.handleTransportSuccess(answer, generation: generation, request: request)
            } catch {
                await self?.handleTransportError(error, generation: generation)
            }
        }

        Task { [weak self, timeTask] in
            await timeTask.value
            await self?.handleTimeout(generation: generation, timeout: capturedTimeout)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.inFlightContinuation = continuation
            }
        } onCancel: {
            Task { [self] in
                await self.cancelIfCurrent(generation: generation)
            }
        }
    }

    /// Cancels any active proposal and bumps the generation so pending calls return nil.
    func cancelAll(through scopeSequence: Int? = nil) {
        if let scopeSequence {
            cancelledThroughScopeSequence = max(cancelledThroughScopeSequence, scopeSequence)
            guard latestScopeSequence <= scopeSequence else { return }
        } else {
            cancelledThroughScopeSequence = max(cancelledThroughScopeSequence, latestScopeSequence)
        }
        currentGeneration += 1
        cancelInFlight()
    }

    private func cancelIfCurrent(generation: UInt64) {
        guard generation == currentGeneration else { return }
        cancelAll()
    }

    private func cancelInFlight() {
        transportTask?.cancel()
        transportTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        if let cont = inFlightContinuation {
            inFlightContinuation = nil
            cont.resume(returning: nil)
        }
    }

    private func deliver(_ proposal: AssistantProposal?) {
        currentGeneration += 1
        cleanupTasks()
        guard let cont = inFlightContinuation else { return }
        inFlightContinuation = nil
        cont.resume(returning: proposal)
    }

    private func cleanupTasks() {
        transportTask?.cancel()
        transportTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
    }

    private func handleTransportSuccess(_ text: String, generation: UInt64, request: AssistantProposalRequest) {
        guard generation == currentGeneration else { return }
        let proposal = Self.parseProposal(text: text, request: request)
        deliver(proposal)
    }

    private func handleTransportError(_ error: Error, generation: UInt64) {
        guard generation == currentGeneration else { return }
        if !(error is CancellationError) {
            DebugLogger.shared.log("proposal transport error: \(error)", source: "AssistantBrain")
        }
        deliver(nil)
    }

    private func handleTimeout(generation: UInt64, timeout: TimeInterval) {
        guard generation == currentGeneration else { return }
        DebugLogger.shared.log("proposal timed out after \(timeout)s", source: "AssistantBrain")
        deliver(nil)
    }

    static func buildUserPrompt(_ request: AssistantProposalRequest) -> String {
        var prompt = """
        Callout: \(request.callout)
        Kind: \(request.kind)

        Transcript window:
        \(request.transcriptWindow)

        Retrieved snippets:
        """

        if request.snippets.isEmpty {
            prompt += "\n(none)"
        } else {
            for snippet in request.snippets {
                let idString = snippet.segmentID ?? "no-id"
                prompt += "\n[\(idString)] (\(snippet.source)): \(snippet.text)"
            }
        }

        if !request.citableSegmentIDs.isEmpty {
            prompt += "\n\nCitable segment IDs:\n" + request.citableSegmentIDs.joined(separator: ", ")
        }

        prompt += "\n\nRespond with a single JSON object: {\"text\": \"...\", \"citations\": [\"...\"]}"
        return prompt
    }

    static func parseProposal(text: String, request: AssistantProposalRequest) -> AssistantProposal? {
        guard let firstBrace = text.firstIndex(of: "{"),
              let lastBrace = text.lastIndex(of: "}"),
              firstBrace <= lastBrace else {
            return nil
        }

        let jsonSlice = text[firstBrace...lastBrace]
        guard let data = String(jsonSlice).data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data),
              let dict = jsonObject as? [String: Any] else {
            return nil
        }

        guard let rawText = dict["text"] as? String else {
            return nil
        }

        var cleaned = ModelTextSanitizer.normalizeDashes(rawText).trimmingCharacters(in: .whitespacesAndNewlines)

        while true {
            if (cleaned.hasPrefix("\"") && cleaned.hasSuffix("\"") && cleaned.count >= 2) ||
               (cleaned.hasPrefix("'") && cleaned.hasSuffix("'") && cleaned.count >= 2) ||
               (cleaned.hasPrefix("“") && cleaned.hasSuffix("”") && cleaned.count >= 2) {
                cleaned.removeFirst()
                cleaned.removeLast()
                cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }

        let words = cleaned.split { $0.isWhitespace }
        guard !words.isEmpty else {
            return nil
        }

        let finalText: String
        if words.count > 40 {
            finalText = words.prefix(40).joined(separator: " ")
        } else {
            finalText = cleaned
        }

        let rawCitations: [String]
        if let citationsList = dict["citations"] as? [String] {
            rawCitations = citationsList
        } else if let citationsList = dict["citations"] as? [Any] {
            rawCitations = citationsList.compactMap { $0 as? String }
        } else {
            rawCitations = []
        }

        let allowedCitations = Set(request.citableSegmentIDs)
        var seen = Set<String>()
        var filteredCitations: [String] = []

        for cit in rawCitations {
            if allowedCitations.contains(cit) && !seen.contains(cit) {
                seen.insert(cit)
                filteredCitations.append(cit)
            }
        }

        return AssistantProposal(
            momentID: request.momentID,
            text: finalText,
            citations: filteredCitations
        )
    }
}
